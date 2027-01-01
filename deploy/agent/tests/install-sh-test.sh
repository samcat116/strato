#!/usr/bin/env bash
# Tests for the pure helper functions in ../install.sh.
#
# install.sh has to stay a single curl-able file, so there is no library to
# source: this harness lifts the functions under test out of it with sed and
# runs them against fixture files. The coupling that implies — each function
# must start at column 0 and end with a closing brace at column 0 — is checked
# by extract_function below, which fails loudly rather than silently testing
# nothing if install.sh is reshaped.
#
# Covers helpers with real logic and real consequences: the qemu.conf writer
# (which edits a 0600 root-owned file that can hold VNC/TLS secrets), the
# version comparison behind the libvirt floor, the default-off SPIRE delegate
# grant, the one-token bootstrap response parser, credential renewal, the
# spire-agent upgrade, and the files that hold back Ubuntu's automatic restarts.
# One part runs the whole script, to see that it refuses a host before it uses
# the enrollment token.
#
#   bash deploy/agent/tests/install-sh-test.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_SH="$SCRIPT_DIR/../install.sh"
export FUNCTION_SOURCE="$INSTALL_SH"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

FAILURES=0
CASES=0
# shellcheck disable=SC1091
. "$SCRIPT_DIR/../../tests/lib.sh"

file_mode() {
  if stat -c %a "$1" >/dev/null 2>&1; then
    stat -c %a "$1"
  else
    stat -f %Lp "$1"
  fi
}

# The functions under test, plus the log/warn stubs they call.
HARNESS="$WORK_DIR/harness.sh"
{
  echo 'set -uo pipefail'
  echo 'log() { :; }'
  echo 'warn() { :; }'
  echo 'die() { echo "error: $*" >&2; exit 1; }'
  extract_function decode_bootstrap_value
  extract_function redeem_enrollment
  extract_function set_qemu_conf_key
  extract_function allow_ceph_conf_in_apparmor
  extract_function disable_libvirt_default_network
  extract_function version_ge
  extract_function render_spire_guest_identity_config
  extract_function spire_server_host
  extract_function apt_packages
  extract_function install_deps
  extract_function check_uplink_flags
  extract_function write_host_uplink
  extract_function setup_frr
  extract_function agent_otlp_receiver
  extract_function add_agent_otlp_receiver
  extract_function has_agent_otlp_receiver
  extract_function write_agent_telemetry
  extract_function install_unit
  extract_function installed_agent_name
  extract_function preflight_renewal
  extract_function reset_spire_data_dir_if_reenrolling
  extract_function write_renewed_spire_conf
  extract_function renew_credentials
  extract_function restart_spire_agent
  extract_function upgrade_spire_agent
  extract_function protect_host_services
  extract_function move_old_alloy
  extract_function fetch
  extract_function download_spire_agent
  extract_function install_spire_agent
  extract_function install_alloy
  extract_function install_spiffe_helper
  extract_function install_coredns
  extract_function install_firecracker
  extract_function yes_no
  extract_function holds
  extract_function derive_choices
  extract_function package_installed
  extract_function earlier_choice
  extract_function take_choice
  extract_function take_yes_no
  extract_function load_earlier_choices
  extract_function choice_line
  extract_function save_choices
  extract_function drop_outdated_trust_bundle
} > "$HARNESS"
# shellcheck source=/dev/null
. "$HARNESS"

# --- redeem_enrollment ------------------------------------------------------
# A fresh host has no jq or Strato binary yet. Pin the line protocol and prove
# the parser fills every formerly pasted value without evaluating shell text.

echo "install_unit: shared traversal without systemd"
STRATO_STATE_DIR="$WORK_DIR/manual-state"
USE_SYSTEMD=0
install_unit
check "manual supervisor leaves systemd disabled" 0 "$USE_SYSTEMD"
check "fresh manual-supervisor state root permits traversal" 711 "$(file_mode "$STRATO_STATE_DIR")"
mkdir "$STRATO_STATE_DIR/private-child"
chmod 700 "$STRATO_STATE_DIR" "$STRATO_STATE_DIR/private-child"
install_unit
check "existing manual-supervisor root gets shared traversal" 711 "$(file_mode "$STRATO_STATE_DIR")"
check "private children retain their modes" 700 "$(file_mode "$STRATO_STATE_DIR/private-child")"
STRATO_STATE_DIR="$WORK_DIR/missing-systemctl-state"
MISSING_SYSTEMCTL_MODE=$(
  USE_SYSTEMD=1
  command() {
    if [ "${2:-}" = systemctl ]; then return 1; fi
    builtin command "$@"
  }
  install_unit
  printf '%s' "$USE_SYSTEMD"
)
check "missing systemctl disables unit installation" 0 "$MISSING_SYSTEMCTL_MODE"
check "missing systemctl still prepares the state root" 711 "$(file_mode "$STRATO_STATE_DIR")"

echo "spire_server_host: what goes into server_address"
check "a name" spire.example.com "$(spire_server_host spire.example.com:443)"
check "an IPv4 address" 192.0.2.10 "$(spire_server_host 192.0.2.10:8085)"
check "an IPv6 address without brackets" fd31:64ad:14::40 "$(spire_server_host '[fd31:64ad:14::40]:8085')"

echo "redeem_enrollment: one token derives every bootstrap value"
BOOTSTRAP_FIXTURE="$WORK_DIR/bootstrap.txt"
{
  echo STRATO_AGENT_BOOTSTRAP_V1
  printf '%s' 'wss://agents.example.com/agent/ws' | base64
  printf '%s' 'hv-01' | base64
  printf '%s' 'join-token-value' | base64
  printf '%s' 'spire.example.com:443' | base64
  printf '%s' 'org-a.example.com' | base64
  printf '%s' 'spiffe://platform.example.com/control-plane' | base64
} > "$BOOTSTRAP_FIXTURE"
STUB_DIR="$WORK_DIR/bin"
mkdir -p "$STUB_DIR"
cat > "$STUB_DIR/curl" << 'EOF'
#!/usr/bin/env bash
[ "${CURL_SHOULD_FAIL:-0}" -eq 0 ] || exit 22
while [ "$#" -gt 0 ]; do
  if [ "$1" = -o ]; then
    cp "$BOOTSTRAP_FIXTURE" "$2"
    exit 0
  fi
  shift
done
exit 2
EOF
chmod +x "$STUB_DIR/curl"

export ENROLLMENT_TOKEN=enroll_v1_test
export ENROLLMENT_API_URL=https://cp.example.com/api/agent-enrollments/bootstrap
export EXPLICIT_BOOTSTRAP_VALUES=0
CONTROL_PLANE_URL=""
AGENT_NAME=""
JOIN_TOKEN=""
SPIRE_SERVER_ADDRESS=""
TRUST_DOMAIN=""
CONTROL_PLANE_SPIFFE_ID=""
STRATO_STATE_DIR="$WORK_DIR/state"
ENROLLMENT_CACHE_FILE="$STRATO_STATE_DIR/enrollment-bootstrap-v1"
export BOOTSTRAP_FIXTURE
PATH="$STUB_DIR:$PATH" redeem_enrollment
check "control-plane URL comes from the exchange" \
  'wss://agents.example.com/agent/ws' "$CONTROL_PLANE_URL"
check "agent name comes from the exchange" hv-01 "$AGENT_NAME"
check "SPIRE join token comes from the exchange" join-token-value "$JOIN_TOKEN"
check "SPIRE address comes from the exchange" spire.example.com:443 "$SPIRE_SERVER_ADDRESS"
check "trust domain comes from the exchange" org-a.example.com "$TRUST_DOMAIN"
check "control-plane identity comes from the exchange" \
  spiffe://platform.example.com/control-plane "$CONTROL_PLANE_SPIFFE_ID"
check "the winning bundle is cached with its consumed token" \
  enroll_v1_test "$(head -n 1 "$ENROLLMENT_CACHE_FILE")"
check "the bootstrap recovery cache is root-only" 600 "$(file_mode "$ENROLLMENT_CACHE_FILE")"

CONTROL_PLANE_URL=""
AGENT_NAME=""
JOIN_TOKEN=""
SPIRE_SERVER_ADDRESS=""
TRUST_DOMAIN=""
CONTROL_PLANE_SPIFFE_ID=""
CURL_SHOULD_FAIL=1 PATH="$STUB_DIR:$PATH" redeem_enrollment
check "a rerun on the same host reuses the original agent name" hv-01 "$AGENT_NAME"
check "a rerun on the same host reuses the original join token" join-token-value "$JOIN_TOKEN"

# --- renew_credentials -------------------------------------------------------
# Runs on a working hypervisor, so prove it replaces the SPIRE identity, leaves
# the operator's settings alone, and refuses to do either on the wrong node.

RENEW_LOG="$WORK_DIR/systemctl.log"
# Stands in for systemd. Starting spire-agent creates its socket.
cat > "$STUB_DIR/systemctl" << 'EOF'
#!/usr/bin/env bash
echo "$*" >> "$RENEW_LOG"
if [ "$*" = "start spire-agent.service" ]; then
  python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$SPIRE_SOCKET"
fi
EOF
chmod +x "$STUB_DIR/systemctl"

# renewal_node <dir>: a node enrolled as hv-01 with local SPIRE settings.
renewal_node() {
  mkdir -p "$1/spire" "$1/data"
  export RENEW_LOG SPIRE_SOCKET="$1/workload.sock"
  SPIRE_CONF_DIR="$1/spire"
  SPIRE_DATA_DIR="$1/data"
  UNIT_FILE="$1/strato-agent.service"
  SPIRE_UNIT_FILE="$1/spire-agent.service"
  AGENT_NAME_FILE="$1/agent-name"
  ENROLLMENT_CACHE_FILE="$1/enrollment-bootstrap-v1"
  RENEW_IDENTITY=spiffe://org-a.example.com/agent/hv-01
  CONFIG_FILE="$1/config.toml"
  AGENT_NAME=hv-01
  TRUST_DOMAIN=org-a.example.com
  JOIN_TOKEN=new-token
  TRUST_BUNDLE=""
  USE_SYSTEMD=1
  : > "$RENEW_LOG"
  echo expired > "$SPIRE_DATA_DIR/agent-data.json"
  echo 'network_mode = "ovn"' > "$CONFIG_FILE"
  echo 'ExecStart=/usr/local/bin/strato-agent run --config-file /etc/strato/config.toml --agent-id hv-01' > "$UNIT_FILE"
  touch "$SPIRE_UNIT_FILE"
  cat > "$SPIRE_CONF_DIR/agent.conf" << 'EOF'
agent {
    log_level = "DEBUG"
    server_address = "spire.internal"
    trust_domain = "org-a.example.com"
    # Single-use.
    join_token = "spent-token"
    insecure_bootstrap = true
}
EOF
  chmod 600 "$SPIRE_CONF_DIR/agent.conf"
}
renew() { (PATH="$STUB_DIR:$PATH" renew_credentials) 2>&1; }

echo "renew_credentials: the node that was renewed"
renewal_node "$WORK_DIR/renew"
sed 's/spent-token/new-token/' "$SPIRE_CONF_DIR/agent.conf" > "$WORK_DIR/expected.conf"
renew >/dev/null
check "only the join token changes" "$(cat "$WORK_DIR/expected.conf")" "$(cat "$SPIRE_CONF_DIR/agent.conf")"
check "the SPIRE config stays root-only" 600 "$(file_mode "$SPIRE_CONF_DIR/agent.conf")"
check "the expired identity is gone" "" "$(ls -A "$SPIRE_DATA_DIR")"
check "strato-agent restarts after spire-agent starts" \
  "start spire-agent.service restart strato-agent.service" \
  "$(grep -E '^(start|restart) ' "$RENEW_LOG" | tr '\n' ' ' | sed 's/ $//')"

echo "renew_credentials: running the same command again"
echo current > "$SPIRE_DATA_DIR/agent-data.json"
renew >/dev/null
check "the identity the token was spent on is kept" current "$(cat "$SPIRE_DATA_DIR/agent-data.json")"

echo "renew_credentials: a new trust bundle"
renewal_node "$WORK_DIR/renew-bundle"
echo current-ca > "$WORK_DIR/new-bundle.pem"
export TRUST_BUNDLE="$WORK_DIR/new-bundle.pem"
renew >/dev/null
check "the bundle is installed" current-ca "$(cat "$SPIRE_CONF_DIR/bundle.pem")"
check "the agent is pinned to it" "    trust_bundle_path = \"$SPIRE_CONF_DIR/bundle.pem\"" \
  "$(grep -E 'insecure_bootstrap|trust_bundle_path' "$SPIRE_CONF_DIR/agent.conf")"

echo "renew_credentials: a token for another agent than the command names"
renewal_node "$WORK_DIR/renew-mismatch"
AGENT_NAME=hv-02
if renew >/dev/null; then result=renewed; else result=refused; fi
check "is refused" refused "$result"
check "leaves the identity alone" expired "$(cat "$SPIRE_DATA_DIR/agent-data.json")"
check "restarts nothing" "" "$(cat "$RENEW_LOG")"

echo "renew_credentials: a node whose agents another supervisor runs"
renewal_node "$WORK_DIR/renew-manual"
rm "$UNIT_FILE" "$SPIRE_UNIT_FILE"
OUTPUT="$(pkill() { :; }; log() { echo "$*"; }; renew)"
check "leaves the restarts to that supervisor" "Credentials renewed. Restart spire-agent, then strato-agent." \
  "$(tail -1 <<< "$OUTPUT")"
check "never calls systemctl" "" "$(cat "$RENEW_LOG")"
check "still replaces the identity" "" "$(ls -A "$SPIRE_DATA_DIR")"

echo "renew_credentials: only strato-agent runs elsewhere"
renewal_node "$WORK_DIR/renew-container"
rm "$UNIT_FILE"
renew >/dev/null
check "spire-agent restarts and strato-agent is left alone" "start spire-agent.service" \
  "$(grep -E '^(start|restart) ' "$RENEW_LOG")"

# Redeeming the token cuts off the node it names, so every refusal comes first.
preflight() { (id() { echo 0; }; ENROLLMENT_TOKEN=enroll_v1_test; preflight_renewal) 2>&1 && echo accepted; }

echo "preflight_renewal: which node this is"
renewal_node "$WORK_DIR/preflight"
check "its unit names it" accepted "$(preflight)"
rm "$UNIT_FILE"
check "an unknown name is refused" \
  "error: can't tell which agent this host runs. If it is the one being renewed, write its name to $AGENT_NAME_FILE and run this again" \
  "$(preflight)"
cp "$WORK_DIR/state/enrollment-bootstrap-v1" "$ENROLLMENT_CACHE_FILE"
check "the enrollment it was installed with names it" accepted "$(preflight)"
echo hv-02 > "$AGENT_NAME_FILE"
check "a recorded name wins over that" \
  "error: this node is spiffe://org-a.example.com/agent/hv-02, but the command is for spiffe://org-a.example.com/agent/hv-01; run it there" \
  "$(preflight)"
echo hv-01 > "$AGENT_NAME_FILE"
check "the recorded name is accepted" accepted "$(preflight)"
export RENEW_IDENTITY=spiffe://org-b.example.com/agent/hv-01
check "another trust domain is refused" \
  "error: this node is spiffe://org-a.example.com/agent/hv-01, but the command is for spiffe://org-b.example.com/agent/hv-01; run it there" \
  "$(preflight)"
SPIRE_CONF_DIR="$WORK_DIR/absent"
check "a host without an agent is refused" "error: no Strato agent is installed here" \
  "$(preflight | sed 's/ (.*//')"

# --- set_qemu_conf_key -------------------------------------------------------
# Returns 0 when the file changed, 1 when it already agreed. Callers use that to
# decide whether to restart libvirtd, so "no change" must really mean no change.

# write_keys <file> — the three keys install.sh owns; echoes "changed"/"unchanged".
write_keys() {
  LIBVIRT_QEMU_CONF="$1"
  local changed=0
  if set_qemu_conf_key user '"root"'; then changed=1; fi
  if set_qemu_conf_key group '"root"'; then changed=1; fi
  if set_qemu_conf_key dynamic_ownership 1; then changed=1; fi
  [ "$changed" -eq 1 ] && echo changed || echo unchanged
}

echo "allow_ceph_conf_in_apparmor: QEMU may read the agent's ceph.conf"
LIBVIRT_APPARMOR_DIR="$WORK_DIR/apparmor.d"
STRATO_STATE_DIR=/var/lib/strato
LOCAL_PROFILE="$LIBVIRT_APPARMOR_DIR/local/abstractions/libvirt-qemu"
CEPH_RULE='/var/lib/strato/ceph/*/*/ceph.conf r,'
CONFIGURE_LIBVIRT=1 allow_ceph_conf_in_apparmor
check "a host without the profile is left alone" no "$([ -e "$LOCAL_PROFILE" ] && echo yes || echo no)"
mkdir -p "$LIBVIRT_APPARMOR_DIR/abstractions"
touch "$LIBVIRT_APPARMOR_DIR/abstractions/libvirt-qemu"
CONFIGURE_LIBVIRT=0 allow_ceph_conf_in_apparmor
check "--no-libvirt-config leaves the profile alone" no "$([ -e "$LOCAL_PROFILE" ] && echo yes || echo no)"
mkdir -p "$(dirname "$LOCAL_PROFILE")"
printf '/srv/isos/** r,' > "$LOCAL_PROFILE"
CONFIGURE_LIBVIRT=1 allow_ceph_conf_in_apparmor
CONFIGURE_LIBVIRT=1 allow_ceph_conf_in_apparmor
check "the rule is added once, after the site's own" \
  "$(printf '/srv/isos/** r,\n%s' "$CEPH_RULE")" "$(cat "$LOCAL_PROFILE")"

echo "disable_libvirt_default_network: Strato doesn't use it"
default_network() { # <autostart> <active> <running VM>: the changes it makes
  (
    autostart="$1" active="$2" vm="$3"
    # Like the real one, it writes a line at a time, so a reader that stops at
    # its match breaks the pipe.
    virsh() {
      case "$*" in
        *net-info*)
          printf 'Name:           default\nActive:         %s\n' "$active"
          sleep 0.1
          printf 'Autostart:      %s\n' "$autostart"
          sleep 0.1
          printf 'Bridge:         virbr0\n'
          ;;
        *list*) printf '%s\n' "$vm" ;;
        *) printf '%s;' "${*:3}" >> "$WORK_DIR/virsh-calls" ;;
      esac
    }
    : > "$WORK_DIR/virsh-calls"
    disable_libvirt_default_network
    cat "$WORK_DIR/virsh-calls"
  )
}
check "a new host's network is turned off" "net-autostart --disable default;net-destroy default;" \
  "$(default_network yes yes '')"
check "a running VM keeps its network" "net-autostart --disable default;" "$(default_network yes yes web-1)"
check "a network that is off stays as it is" "" "$(default_network no no '')"

echo "set_qemu_conf_key: a stock libvirt qemu.conf"
STOCK="$WORK_DIR/stock.conf"
cat > "$STOCK" << 'EOF'
# Master configuration file for the QEMU driver.
#vnc_listen = "0.0.0.0"
#user = "libvirt-qemu"
#group = "libvirt-qemu"
#dynamic_ownership = 1
#security_driver = "selinux"
EOF
chmod 600 "$STOCK"
STOCK_COMMENTS="$(grep '^#' "$STOCK")"
check "first run reports a change" changed "$(write_keys "$STOCK")"
check "re-run is a no-op (no daemon restart)" unchanged "$(write_keys "$STOCK")"
check "0600 mode survives the append path" 600 "$(file_mode "$STOCK")"
check "the agent's uid is written" 'user = "root"' "$(grep '^user' "$STOCK")"
check "dynamic_ownership is left on" 'dynamic_ownership = 1' "$(grep '^dynamic_ownership' "$STOCK")"
# Verbatim, not a count: those lines are the documentation an operator reads, and
# the writer must never mistake a commented default for an assignment. Selecting
# the original lines back out of the edited file proves each survived intact and
# in order (the file also gains our own managed-block comments, which is fine).
check "libvirt's commented defaults are untouched" \
  "$STOCK_COMMENTS" "$(grep -Fxf <(printf '%s\n' "$STOCK_COMMENTS") "$STOCK")"

echo "set_qemu_conf_key: a host configured the wrong way by hand"
WRONG="$WORK_DIR/wrong.conf"
cat > "$WRONG" << 'EOF'
user = "libvirt-qemu"
group   =    "kvm"
dynamic_ownership = 0
security_driver = "apparmor"
EOF
chmod 600 "$WRONG"
# This fixture is the one that exercises the rewrite path (the stock file has no
# uncommented assignments, so it appends instead). A permissive umask is forced
# for it: qemu.conf holds VNC/SPICE passwords and TLS material, and the rewrite
# must carry the original 0600 across rather than inherit whatever the caller's
# umask would give a fresh temp file — under a strict umask that bug hides.
check "the wrong values are corrected" changed "$(umask 022; write_keys "$WRONG")"
check "0600 mode survives the rewrite path" 600 "$(file_mode "$WRONG")"
check "dynamic_ownership = 0 is turned back on" 'dynamic_ownership = 1' "$(grep '^dynamic_ownership' "$WRONG")"
check "AppArmor is left enabled" 'security_driver = "apparmor"' "$(grep '^security_driver' "$WRONG")"
check "and then it settles" unchanged "$(write_keys "$WRONG")"

echo "set_qemu_conf_key: duplicate assignments (libvirt honors the last)"
DUPES="$WORK_DIR/dupes.conf"
printf 'user = "root"\nuser = "libvirt-qemu"\ngroup = "root"\ndynamic_ownership = 1\n' > "$DUPES"
chmod 600 "$DUPES"
# The effective value is the second line, so this file is NOT already correct —
# reading only the first would silently skip the fix.
check "a trailing wrong duplicate is caught" changed "$(write_keys "$DUPES")"
check "duplicates collapse to one line" 1 "$(grep -c '^user' "$DUPES")"
check "and the surviving value is ours" 'user = "root"' "$(grep '^user' "$DUPES")"
check "collapsing converges" unchanged "$(write_keys "$DUPES")"

echo "set_qemu_conf_key: values are data, not sed patterns"
ODD="$WORK_DIR/odd.conf"
printf 'user = "a|b&c"\n' > "$ODD"
# shellcheck disable=SC2034  # read by set_qemu_conf_key, sourced from install.sh
LIBVIRT_QEMU_CONF="$ODD"
set_qemu_conf_key user '"root"' >/dev/null
check "a value with | and & is replaced verbatim" 'user = "root"' "$(grep '^user' "$ODD")"

# --- version_ge --------------------------------------------------------------
# The libvirt floor. A wrong answer here either strands a supported host or
# admits one whose checkpoints will fail.

echo "version_ge: the libvirt 11.5 floor"
ge() { if version_ge "$1" "$2"; then echo yes; else echo no; fi; }
check "10.0.0 is below 11.5.0 (Ubuntu 24.04)"      no  "$(ge 10.0.0 11.5.0)"
check "11.5.0 exactly meets the floor"             yes "$(ge 11.5.0 11.5.0)"
check "11.5 with an implied patch meets it"        yes "$(ge 11.5 11.5.0)"
check "12.0.0 clears it (Ubuntu 26.04)"            yes "$(ge 12.0.0 11.5.0)"
check "11.4.99 does not clear it"                  no  "$(ge 11.4.99 11.5.0)"
check "9.10.0 compares numerically, not lexically" no  "$(ge 9.10.0 11.5.0)"
check "a non-numeric version is refused"           no  "$(ge abc 11.5.0)"
check "an empty version is refused"                no  "$(ge '' 11.5.0)"

# --- apt_packages -----------------------------------------------------------
# External Ceph is a client-only feature, but every installed host needs the
# userspace `rbd` frontend before it can truthfully advertise that capability.

echo "apt_packages: Ceph client tooling"
# shellcheck disable=SC2034  # read by apt_packages, sourced from install.sh
ARCH=x86_64
# shellcheck disable=SC2034  # read by apt_packages, sourced from install.sh
NETWORK_MODE=user
# shellcheck disable=SC2034  # read by apt_packages, sourced from install.sh
INSTALL_TELEMETRY=0
# shellcheck disable=SC2034  # read by apt_packages, sourced from install.sh
CEPH_CLUSTER=0
PACKAGES="$(apt_packages)"
check "ceph-common is installed exactly once" 1 \
  "$(printf '%s\n' "$PACKAGES" | grep -cx ceph-common)"
check "namespaced RBD keeps its separate libvirt 11.6 floor" 1 \
  "$(grep -c '^LIBVIRT_NAMESPACED_RBD_MIN_VERSION="11.6.0"$' "$INSTALL_SH")"

check "a host runs no Ceph daemons unless asked to" 0 "$(printf '%s\n' "$PACKAGES" | grep -cx cephadm)"
CEPH_CLUSTER=1
check "a host for the site's cluster gets what cephadm needs" "cephadm podman lvm2 chrony openssh-server" \
  "$(apt_packages | grep -xE 'cephadm|podman|lvm2|chrony|openssh-server' | xargs)"
INSTALLED="$(
  # shellcheck disable=SC2034  # read by install_deps, sourced from install.sh
  INSTALL_DEPS=1
  apt-get() { echo "$*"; }
  install_deps
)"
check "cephadm doesn't bring Docker along" "-q install -y --no-install-recommends cephadm" \
  "$(printf '%s\n' "$INSTALLED" | grep -w cephadm)"
# shellcheck disable=SC2034  # read by apt_packages, sourced from install.sh
CEPH_CLUSTER=0

check "a node without SDN gets no FRR" 0 "$(printf '%s\n' "$PACKAGES" | grep -c frr)"
# shellcheck disable=SC2034  # read by functions sourced from install.sh
NETWORK_MODE=ovn
check "an SDN node gets FRR and its reload script" "frr frr-pythontools" "$(apt_packages | grep frr | xargs)"

# --- upgrade_spire_agent -----------------------------------------------------

echo "upgrade_spire_agent"
UPGRADE_DIR="$WORK_DIR/upgrade"
mkdir -p "$UPGRADE_DIR/stubs" "$UPGRADE_DIR/bin"
export UPGRADE_LOG="$UPGRADE_DIR/systemctl.log"
# A spire-agent that knows its version and whether it is healthy.
fake_spire_agent() { # <path> <version> <healthy: 0|1> [accepts its config: 0|1]
  cat > "$1" << EOF
#!/bin/sh
case "\$1" in
  --version) echo "$2" ;;
  healthcheck) [ "$3" = 1 ] ;;
  validate) [ "${4:-1}" = 1 ] ;;
esac
EOF
  chmod +x "$1"
}
printf '#!/bin/sh\necho "$*" >> "$UPGRADE_LOG"\n' > "$UPGRADE_DIR/stubs/systemctl"
printf '#!/bin/sh\n' > "$UPGRADE_DIR/stubs/sleep"
chmod +x "$UPGRADE_DIR/stubs"/*
upgrade() { # <healthy now> <healthy after> <config accepted> — echoes the outcome
  rm -f "$UPGRADE_DIR/bin"/*
  fake_spire_agent "$UPGRADE_DIR/bin/spire-agent" 1.9.6 "$1"
  run_upgrade 1.9.6 "$2" "$3"
}
run_upgrade() { # <version of the running process> <healthy after> <config accepted>
  : > "$UPGRADE_LOG"
  (
    # shellcheck disable=SC2034  # read by functions sourced from install.sh
    SPIRE_VERSION=1.16.1 SPIRE_CONF_DIR="$UPGRADE_DIR" SPIRE_UNIT_FILE="$UPGRADE_DIR/unit" SPIRE_SOCKET=/none
    running_version="$1" healthy_after="$2" accepted="$3"
    # shellcheck disable=SC2329  # called by upgrade_spire_agent
    running_spire_agent_version() { echo "$running_version"; }
    # shellcheck disable=SC2329  # called by upgrade_spire_agent
    download_spire_agent() {
      echo downloaded >> "$UPGRADE_LOG"
      fake_spire_agent "$1/spire-agent" 1.16.1 "$healthy_after" "$accepted"
    }
    PATH="$UPGRADE_DIR/stubs:$PATH" upgrade_spire_agent
  ) >/dev/null 2>&1 && echo upgraded || echo failed
}
running_version() { "$UPGRADE_DIR/bin/spire-agent" --version; }
UPGRADE_RESTART="--job-mode=ignore-dependencies restart spire-agent.service"

touch "$UPGRADE_DIR/agent.conf"
check "a host without the installer's unit is refused" failed "$(upgrade 1 1 1)"
echo "ExecStart=$UPGRADE_DIR/bin/spire-agent run -config $UPGRADE_DIR/agent.conf" > "$UPGRADE_DIR/unit"

check "a healthy node is upgraded" upgraded "$(upgrade 1 1 1)"
check "to the pinned version" 1.16.1 "$(running_version)"
check "keeping the old binary" 1.9.6 "$("$UPGRADE_DIR/bin/spire-agent.prev" --version)"
check "without restarting strato-agent, which requires the unit" "$UPGRADE_RESTART" \
  "$(grep restart "$UPGRADE_LOG")"

check "a second run succeeds" upgraded "$(run_upgrade 1.16.1 1 1)"
check "and leaves the node alone" "" "$(cat "$UPGRADE_LOG")"
check "a run after one that stopped before the restart succeeds" upgraded "$(run_upgrade 1.9.6 1 1)"
check "and restarts without another download" "$UPGRADE_RESTART" "$(grep -v reset-failed "$UPGRADE_LOG")"
check "keeping the old binary for a rollback" 1.9.6 "$("$UPGRADE_DIR/bin/spire-agent.prev" --version)"

check "a new version that never gets healthy fails" failed "$(upgrade 1 0 1)"
check "and the old one is back" 1.9.6 "$(running_version)"
check "after a second restart" 2 "$(grep -c "^$UPGRADE_RESTART\$" "$UPGRADE_LOG")"

check "a config the new version refuses fails" failed "$(upgrade 1 1 0)"
check "before anything changes" "1.9.6 0" "$(running_version) $(grep -c restart "$UPGRADE_LOG")"

check "a node that is already unhealthy fails" failed "$(upgrade 0 1 1)"
check "before the download" "" "$(cat "$UPGRADE_LOG")"

# --- uplink flags ------------------------------------------------------------

echo "check_uplink_flags: refused before the enrollment token is used up"
# uplink <links> <loopback> <AS number> — echoes "ok" or the error.
uplink() {
  (
    read -r -a UPLINK_LINKS <<< "$1"
    UPLINK_LOOPBACK="$2" UPLINK_LOOPBACK6="" UPLINK_AS_NUMBER="$3"
    check_uplink_flags 2>&1 && echo ok
  )
}
TOGETHER="error: --uplink-link, --uplink-loopback and --uplink-as-number go together"
check "no flags is fine" ok "$(uplink "" "" "")"
check "two links, one with an address" ok "$(uplink "eth0 eth1=192.0.2.1" 10.255.0.1 64512)"
check "links alone are refused" "$TOGETHER" "$(uplink "eth0" "" "")"
check "an AS number alone is refused" "$TOGETHER" "$(uplink "" "" 64512)"
check "a value that would break the config file is refused" \
  "error: 'eth0\"]' is not a valid link or address" "$(uplink 'eth0"]' 10.255.0.1 64512)"
check "an AS number has to be a number" \
  "error: --uplink-as-number must be a number (got '1.1')" "$(uplink eth0 10.255.0.1 1.1)"
check "a node without SDN has no uplink" \
  "error: the --uplink flags need --network-mode ovn" "$(NETWORK_MODE=user uplink eth0 10.255.0.1 64512)"

echo "write_host_uplink: the flags reach the agent's config"
CONFIG_FILE="$WORK_DIR/uplink.toml"
printf '[spiffe]\nenabled = true\n' > "$CONFIG_FILE"
# shellcheck disable=SC2034  # read by functions sourced from install.sh
UPLINK_LINKS=(eth0 eth1=192.0.2.1) UPLINK_LOOPBACK=10.255.0.1 UPLINK_LOOPBACK6=2001:db8::1 UPLINK_AS_NUMBER=64512
write_host_uplink
# shellcheck disable=SC2034  # read by functions sourced from install.sh
UPLINK_LOOPBACK=10.255.0.99
write_host_uplink
check "in a section of their own, written once" \
  "$(printf '[spiffe]\nenabled = true\n\n[host_uplink]\nloopback = "10.255.0.1"\nloopback6 = "2001:db8::1"\nlinks = ["eth0", "eth1=192.0.2.1"]')" \
  "$(cat "$CONFIG_FILE")"

echo "setup_frr: the agent sets up FRR"
STRATO_AGENT_BIN="$STUB_DIR/strato-agent"
printf '#!/bin/sh\necho "$*"\nexit "${SETUP_STATUS:-0}"\n' > "$STRATO_AGENT_BIN"
chmod +x "$STRATO_AGENT_BIN"
cp "$STRATO_AGENT_BIN" "$STUB_DIR/vtysh"
check "with the site's AS number" "setup-frr --config-file $CONFIG_FILE --as-number 64512" \
  "$(PATH="$STUB_DIR:$PATH" setup_frr)"
check "without one when there are no uplink flags" "setup-frr --config-file $CONFIG_FILE" \
  "$(UPLINK_AS_NUMBER="" PATH="$STUB_DIR:$PATH" setup_frr)"
if (export SETUP_STATUS=1; PATH="$STUB_DIR:$PATH" setup_frr) >/dev/null; then result=continues; else result=stops; fi
check "a failure doesn't stop the install" continues "$result"
check "before the install waits for SPIRE, which FRR may have to connect" "write_config setup_frr setup_spire" \
  "$(grep -xE 'write_config|setup_frr|setup_spire' "$INSTALL_SH" | tr '\n' ' ' | sed 's/ $//')"

# --- write_agent_telemetry ---------------------------------------------------

echo "write_agent_telemetry: the agent sends metrics only where something receives them"
# shellcheck disable=SC2034  # read by functions sourced from install.sh
AGENT_OTLP_ADDRESS="$(sed -n 's/^AGENT_OTLP_ADDRESS="\(.*\)"$/\1/p' "$INSTALL_SH")"
AGENT_TOML="$WORK_DIR/telemetry.toml"
DROPIN="$WORK_DIR/strato-agent.service.d/50-telemetry.conf"
printf '[spiffe]\nenabled = true\n' > "$AGENT_TOML"
agent_otlp_receiver > "$WORK_DIR/new.alloy"
printf 'prometheus.exporter.unix "host" { }\n' > "$WORK_DIR/old.alloy"
# agent_metrics <config.alloy> <INSTALL_TELEMETRY>: where the agent is told to send.
agent_metrics() {
  INSTALL_TELEMETRY="$2" write_agent_telemetry "$1" "$AGENT_TOML" "$DROPIN" >/dev/null
  sed -n 's/^Environment=TELEMETRY_OTLP_ENDPOINT=//p' "$DROPIN" 2>/dev/null
}
check "to the Alloy that install.sh configures" "http://127.0.0.1:4318" "$(agent_metrics "$WORK_DIR/new.alloy" 1)"
check "which listens on that address" 1 "$(grep -c 'endpoint = "127.0.0.1:4318"' "$WORK_DIR/new.alloy")"
check "and which a new config.alloy has" 1 \
  "$(sed -n '/cat > "$ALLOY_CONF_DIR\/config.alloy" << EOF/,/^EOF$/p' "$INSTALL_SH" | grep -cx '$(agent_otlp_receiver)')"
check "not to one from before agent metrics" "" "$(agent_metrics "$WORK_DIR/old.alloy" 1)"
sed 's/:4318/:14318/' "$WORK_DIR/new.alloy" > "$WORK_DIR/other-port.alloy"
check "nor to one that listens on another port" "" "$(agent_metrics "$WORK_DIR/other-port.alloy" 1)"
grep -v 'endpoint = ' "$WORK_DIR/new.alloy" > "$WORK_DIR/default-port.alloy"
check "but to one that leaves the port to Alloy's default" "http://127.0.0.1:4318" \
  "$(agent_metrics "$WORK_DIR/default-port.alloy" 1)"
printf 'otelcol.receiver.otlp "mine" {\n  http { }\n}\n' > "$WORK_DIR/one-line.alloy"
check "also written on one line" "http://127.0.0.1:4318" "$(agent_metrics "$WORK_DIR/one-line.alloy" 1)"
sed 's/^ *//' "$WORK_DIR/new.alloy" > "$WORK_DIR/unindented.alloy"
check "and without any indentation" "http://127.0.0.1:4318" "$(agent_metrics "$WORK_DIR/unindented.alloy" 1)"
sed 's/endpoint = .*/endpoint = sys.env("OTLP_ADDRESS")/' "$WORK_DIR/new.alloy" > "$WORK_DIR/variable.alloy"
check "not to one whose address isn't written in the file" "" "$(agent_metrics "$WORK_DIR/variable.alloy" 1)"
{ printf '/** Mine **/\n/* a * b\n ***/ // /*\n'; cat "$WORK_DIR/new.alloy"; } > "$WORK_DIR/stars.alloy"
check "with any comment before it" "http://127.0.0.1:4318" "$(agent_metrics "$WORK_DIR/stars.alloy" 1)"
printf 'otelcol.receiver.otlp "mine" {\n  grpc { }\n}\n' > "$WORK_DIR/grpc.alloy"
check "and not to one that takes only gRPC" "" "$(agent_metrics "$WORK_DIR/grpc.alloy" 1)"
printf 'otelcol.receiver.otlp "mine" {\n  grpc { } // http { }\n  /* http {\n  } */\n}\n' > "$WORK_DIR/comment.alloy"
check "even with HTTP in a comment" "" "$(agent_metrics "$WORK_DIR/comment.alloy" 1)"
check "and what an earlier run set is taken back" missing "$([ -e "$DROPIN" ] && echo present || echo missing)"
check "not with --no-telemetry" "" "$(agent_metrics "$WORK_DIR/new.alloy" 0)"
mkdir -p "$(dirname "$DROPIN")"
printf '[Service]\nEnvironment=TELEMETRY_OTLP_ENDPOINT=http://collector:4318\n' > "$(dirname "$DROPIN")/10-own.conf"
check "nor over a drop-in of the operator's own" "" "$(agent_metrics "$WORK_DIR/new.alloy" 1)"
rm "$(dirname "$DROPIN")/10-own.conf"
printf '\n[telemetry]\ntraces_endpoint = "http://tempo:4318"\n' >> "$AGENT_TOML"
check "also when the operator set up traces" "http://127.0.0.1:4318" "$(agent_metrics "$WORK_DIR/new.alloy" 1)"
printf 'otlp_endpoint = "http://collector:4318"\n' >> "$AGENT_TOML"
check "and not over the operator's own endpoint" "" "$(agent_metrics "$WORK_DIR/new.alloy" 1)"
printf '[telemetry]\n# otlp_endpoint = "x"\n[other]\notlp_endpoint = "x"\n' > "$AGENT_TOML"
check "whose section and key it reads exactly" "http://127.0.0.1:4318" "$(agent_metrics "$WORK_DIR/new.alloy" 1)"

echo "add_agent_otlp_receiver: a re-run turns the metrics on, and leaves an operator's choice alone"
# receivers <config.alloy> <INSTALL_TELEMETRY>: how many it has after two runs.
receivers() {
  for _ in 1 2; do INSTALL_TELEMETRY="$2" add_agent_otlp_receiver "$1" >/dev/null; done
  grep -c '^otelcol.receiver.otlp "strato_agent"' "$1"
}
earlier_alloy() {
  printf '%s\n' '// Written by install.sh; edit freely — re-runs leave this file in place.' \
    'prometheus.remote_write "strato" {' '}' '// the operator was here' > "$WORK_DIR/earlier.alloy"
}
printf '[spiffe]\nenabled = true\n' > "$AGENT_TOML"
earlier_alloy
echo 'local.file_match "logs" { path_targets = [{"__path__" = "/var/log/*.log"}] }' >> "$WORK_DIR/earlier.alloy"
cp "$WORK_DIR/earlier.alloy" "$WORK_DIR/earlier.copy"
check "not with --no-telemetry" 0 "$(receivers "$WORK_DIR/earlier.alloy" 0)"
check "added once to an earlier installer's file" 1 "$(receivers "$WORK_DIR/earlier.alloy" 1)"
check "which keeps its other lines" 1 "$(grep -c 'the operator was here' "$WORK_DIR/earlier.alloy")"
check "with the previous version beside it" same \
  "$(cmp -s "$WORK_DIR/earlier.copy" "$WORK_DIR/earlier.alloy.before-agent-metrics" && echo same || echo different)"
check "and then the agent sends there" "http://127.0.0.1:4318" "$(agent_metrics "$WORK_DIR/earlier.alloy" 1)"
earlier_alloy
echo '// otelcol.receiver.otlp "strato_agent" { }' >> "$WORK_DIR/earlier.alloy"
check "not where the operator commented it out" 0 "$(receivers "$WORK_DIR/earlier.alloy" 1)"
earlier_alloy
echo 'otelcol.exporter.prometheus "strato_agent" { }' >> "$WORK_DIR/earlier.alloy"
check "nor where only its exporter is left" 0 "$(receivers "$WORK_DIR/earlier.alloy" 1)"
check "and not to a file of the operator's own" 0 "$(receivers "$WORK_DIR/old.alloy" 1)"

# --- refusing a host before the token is used ---------------------------------
# The control plane accepts the token once. These run the real script with
# stand-ins for what it calls, and look at which requests it made.

echo "install.sh: a host that can't be installed keeps its enrollment token"
REFUSAL_BIN="$WORK_DIR/refusal-bin"
mkdir -p "$REFUSAL_BIN"
cat > "$REFUSAL_BIN/curl" << 'EOF'
#!/usr/bin/env bash
echo "$*" >> "$REQUESTS"
case "$*" in *enroll_v1*) exit 22 ;; esac
[ "${AGENT_EXISTS:-1}" -eq 1 ]
EOF
printf '#!/bin/sh\necho "${FAKE_UID:-0}"\n' > "$REFUSAL_BIN/id"
printf '#!/bin/sh\nexit 0\n' > "$REFUSAL_BIN/apt-get"
printf '#!/bin/sh\nprintf "libvirt-daemon-system:\\n  Installed: (none)\\n  Candidate: %%s\\n" "$LIBVIRT"\n' \
  > "$REFUSAL_BIN/apt-cache"
chmod +x "$REFUSAL_BIN"/*
export REQUESTS="$WORK_DIR/requests"

# refusal <flag...>: "used" when the token was sent, and otherwise the error.
refusal() {
  : > "$REQUESTS"
  local output
  output="$(PATH="$REFUSAL_BIN:$PATH" bash "$INSTALL_SH" --enrollment-token enroll_v1_test \
    --enrollment-api-url https://cp.example.com/bootstrap "$@" 2>&1)"
  if grep -q enroll_v1_test "$REQUESTS"; then echo used; else printf '%s\n' "$output" | sed -n 's/^error: //p'; fi
}
export LIBVIRT=12.0.0-1ubuntu5
check "a supported host uses it" used "$(refusal)"
check "without root" "must run as root: add sudo before bash in the install command" "$(FAKE_UID=1000 refusal)"
check "on Ubuntu 24.04" 1 "$(LIBVIRT=10.0.0-2ubuntu8.6 refusal | grep -c '^apt offers libvirt 10.0.0-2ubuntu8.6 here, and Strato needs 11.5.0')"
check "where apt has no libvirt" 1 "$(LIBVIRT='(none)' refusal | grep -c '^apt offers libvirt (none) here')"
check "an epoch isn't the version" 1 "$(LIBVIRT=99:10.0.0-1 refusal | grep -c '^apt offers libvirt 99:10.0.0-1')"
check "unless the operator installs the packages" used "$(LIBVIRT=10.0.0-2ubuntu8.6 refusal --no-deps)"
check "when the version has no build" 1 \
  "$(AGENT_EXISTS=0 refusal --version main-aaaaaaaaaaaa | grep -c "^no strato-agent to download for .* at version 'main-aaaaaaaaaaaa'")"
check "with a trust bundle that isn't there" "trust bundle not found: /nonexistent.pem" \
  "$(refusal --trust-bundle /nonexistent.pem)"
check "with an unknown network mode" "--network-mode must be 'ovn' or 'user' (got 'bridge')" \
  "$(refusal --network-mode bridge)"
unset LIBVIRT REQUESTS

# --- choices from earlier runs -------------------------------------------------
# A second run without options must not bring back what the first one left out.

FIXTURES="$SCRIPT_DIR/fixtures"
# with_host <directory> <command...>: runs it with that directory as the host's /
with_host() (
  root="$1"; shift
  # shellcheck disable=SC2034  # read by the functions under test
  {
    CONFIG_FILE="$root/etc/strato/config.toml" STRATO_CONF_DIR="$root/etc/strato"
    HOST_SETUP_FILE="$root/etc/strato/host-setup.conf" STRATO_STATE_DIR="$root/var/lib/strato"
    SPIRE_CONF_DIR="$root/etc/spire" LIBVIRT_QEMU_CONF="$root/etc/libvirt/qemu.conf"
    UNIT_FILE="$root/etc/systemd/system/strato-agent.service"
    SPIRE_UNIT_FILE="$root/etc/systemd/system/spire-agent.service"
    ALLOY_UNIT_FILE="$root/etc/systemd/system/strato-alloy.service" ALLOY_BIN="$root/usr/local/lib/strato/alloy"
    OLD_ALLOY_UNIT_FILE="$root/etc/systemd/system/alloy.service"
    NETWORK_MODE=ovn BIN_DIR=/usr/local/bin INSTALL_DEPS=1 CONFIGURE_LIBVIRT=1 USE_SYSTEMD=1 CEPH_CLUSTER=0
    INSTALL_SANDBOX_GUEST=0 ENABLE_GUEST_IDENTITY=0 INSTALL_TELEMETRY=1 TRUST_BUNDLE="" INGEST_URL=""
    REPO=samcat116/strato DEFAULT_REPO=samcat116/strato APPLIED_VERSION=""
    SPIRE_VERSION=2.0.0 ALLOY_VERSION=v2.0.0 CHOSEN_REPO="" CHOSEN_SPIRE_VERSION="" CHOSEN_ALLOY_VERSION=""
    SPIFFE_HELPER_VERSION=v2.0.0 CHOSEN_SPIFFE_HELPER_VERSION=""
    EARLIER_CHOICES="" EARLIER_SANDBOX_GUEST=0 EARLIER_TRUST_BUNDLE=0
  }
  package_installed() { case " ${HOST_PACKAGES-libvirt-daemon-system} " in *" $1 "*) ;; *) return 1 ;; esac; }
  "$@"
)
choice() { sed -n "s/^$1 = //p"; }

echo "derive_choices: a host from before the choices were written down"
check "everything that shows on it" "" \
  "$(diff "$FIXTURES/host-v0.1.6-choices.conf" <(with_host "$FIXTURES/host-v0.1.6" derive_choices))"
OLD_HOST="$WORK_DIR/old-host"
cp -r "$FIXTURES/host-v0.1.6" "$OLD_HOST"
rm "$OLD_HOST/etc/systemd/system/alloy.service"
sed -i.bak -e '/admin_socket_path/d' -e '/trust_bundle_path/d' "$OLD_HOST/etc/spire/agent.conf"
sed -i.bak 's/network_mode = "ovn"/network_mode = "user"/' "$OLD_HOST/etc/strato/config.toml"
printf 'user = "libvirt-qemu"\n' > "$OLD_HOST/etc/libvirt/qemu.conf"
sed -i.bak 's|^ExecStart=/usr/local/bin/|ExecStart=/opt/strato/bin/|' "$OLD_HOST/etc/systemd/system/spire-agent.service"
sed -i.bak 's|samcat116/strato|someone/fork|' "$OLD_HOST/etc/systemd/system/strato-agent.service"
DERIVED="$(HOST_PACKAGES="cephadm" with_host "$OLD_HOST" derive_choices)"
check "--no-telemetry" no "$(choice telemetry <<< "$DERIVED")"
check "--network-mode user" user "$(choice network_mode <<< "$DERIVED")"
check "--no-deps" no "$(choice packages <<< "$DERIVED")"
check "--no-libvirt-config" no "$(choice libvirt_config <<< "$DERIVED")"
check "--ceph-cluster" yes "$(choice ceph_cluster <<< "$DERIVED")"
check "--bin-dir" /opt/strato/bin "$(choice bin_dir <<< "$DERIVED")"
check "--repo" someone/fork "$(choice repository <<< "$DERIVED")"
check "without --enable-guest-identity" no "$(choice guest_identity <<< "$DERIVED")"
check "without --trust-bundle" no "$(choice trust_bundle <<< "$DERIVED")"
rm "$OLD_HOST/etc/systemd/system/spire-agent.service"
check "--no-systemd" no "$(with_host "$OLD_HOST" derive_choices | choice systemd)"
check "a host that wasn't set up yet has none" "" "$(with_host "$WORK_DIR/nothing" derive_choices)"

echo "load_earlier_choices and save_choices: a second run"
NEW_HOST="$WORK_DIR/new-host"
first_run() {
  # The chosen SPIRE version is what this release installs anyway.
  # shellcheck disable=SC2034  # read by save_choices
  CHOSEN_SPIRE_VERSION=2.0.0 CHOSE_TELEMETRY=0 NETWORK_MODE=user ENABLE_GUEST_IDENTITY=1 INSTALL_SANDBOX_GUEST=1 \
    TRUST_BUNDLE=/tmp/bundle.pem CHOSEN_ALLOY_VERSION=v1.0.0 APPLIED_VERSION=v0.1.7
  save_choices
}
second_run() {
  load_earlier_choices
  echo "$INSTALL_TELEMETRY $NETWORK_MODE $ENABLE_GUEST_IDENTITY $EARLIER_SANDBOX_GUEST ${TRUST_BUNDLE#"$SPIRE_CONF_DIR"/}"
  echo "$SPIRE_VERSION $ALLOY_VERSION $APPLIED_VERSION"
}
with_host "$NEW_HOST" first_run
check "keeps the first one's choices" "0 user 1 1 bundle.pem" "$(with_host "$NEW_HOST" second_run | head -1)"
check "and a version only if it was chosen" "2.0.0 v1.0.0 v0.1.7" "$(with_host "$NEW_HOST" second_run | tail -1)"
echo "from_a_newer_release = 1" >> "$NEW_HOST/etc/strato/host-setup.conf"
cp "$NEW_HOST/etc/strato/host-setup.conf" "$WORK_DIR/first-choices"
later_release() { SPIRE_VERSION=3.0.0; load_earlier_choices; echo "$SPIRE_VERSION"; }
check "a chosen version stays when a later release has another default" 2.0.0 "$(with_host "$NEW_HOST" later_release)"
save_again() { load_earlier_choices; CHOSE_TELEMETRY="$INSTALL_TELEMETRY" save_choices; }
with_host "$NEW_HOST" save_again
check "saving them again changes nothing" "" "$(diff "$WORK_DIR/first-choices" "$NEW_HOST/etc/strato/host-setup.conf")"
check "and leaves nothing else behind" host-setup.conf "$(ls "$NEW_HOST/etc/strato")"
echo "telemetry = maybe" >> "$NEW_HOST/etc/strato/host-setup.conf"
check "a choice that can't be understood stops it" 1 \
  "$(with_host "$NEW_HOST" load_earlier_choices 2>&1 | grep -c "telemetry in .* must be yes or no (got 'maybe')")"

echo "drop_outdated_trust_bundle: another trust domain"
# bundle_for <trust domain of the new enrollment>
bundle_for() {
  # shellcheck disable=SC2034  # read by the function under test
  EARLIER_TRUST_BUNDLE=1 TRUST_BUNDLE=bundle.pem TRUST_DOMAIN="$1"
  drop_outdated_trust_bundle
  echo "$TRUST_BUNDLE"
}
check "the same one keeps the bundle" bundle.pem "$(with_host "$FIXTURES/host-v0.1.6" bundle_for org.example.com)"
check "another one doesn't" "" "$(with_host "$FIXTURES/host-v0.1.6" bundle_for other.example.com)"

# --- protect_host_services ---------------------------------------------------

echo "protect_host_services: automatic updates don't restart the agent or the VMs' network"
NEEDRESTART_CONF_DIR="$WORK_DIR/needrestart"
APT_CONF_DIR="$WORK_DIR/apt.conf.d"
NEEDRESTART_CONF="$NEEDRESTART_CONF_DIR/50-strato.conf"
UPDATES_CONF="$APT_CONF_DIR/52strato-unattended-upgrades"
# protect <INSTALL_DEPS> <NETWORK_MODE>: "held" when package updates are too.
protect() {
  rm -rf "$NEEDRESTART_CONF_DIR" "$APT_CONF_DIR"
  (
    apt-get() { :; }
    INSTALL_DEPS="$1" NETWORK_MODE="$2" protect_host_services
  )
  [ -f "$UPDATES_CONF" ] && echo held || echo free
}
check "a node with SDN also holds back the packages" held "$(protect 1 ovn)"
# As needrestart reads it: a Perl snippet that is evaluated beside its own list.
restarted() { # <service>
  # shellcheck disable=SC2016  # Perl's variables
  perl -e '
    our %nrconf = (override_rc => { qr(^libvirt) => 0 });
    open(my $file, "<", $ARGV[0]) or die; local $/; eval <$file>; die $@ if $@;
    print((grep { $ARGV[1] =~ /$_/ && !$nrconf{override_rc}{$_} } keys %{$nrconf{override_rc}}) ? "no" : "yes");
  ' "$NEEDRESTART_CONF" "$1.service"
}
if command -v perl >/dev/null 2>&1; then
  for service in strato-agent strato-alloy spire-agent openvswitch-switch ovs-vswitchd ovsdb-server ovn-controller; do
    check "$service isn't restarted" no "$(restarted "$service")"
  done
  check "Ubuntu's own list still applies" no "$(restarted libvirtd)"
  check "other services are restarted as before" yes "$(restarted ssh)"
fi
if command -v apt-config >/dev/null 2>&1; then
  check "apt reads the held packages" 'openvswitch- ovn- frr' \
    "$(APT_CONFIG="$UPDATES_CONF" apt-config dump | sed -n 's/^Unattended-Upgrade::Package-Blacklist:: "\(.*\)";/\1/p' | xargs)"
fi
check "--no-deps leaves updates to the operator" free "$(protect 0 ovn)"
check "but still stops the restarts" yes "$([ -f "$NEEDRESTART_CONF" ] && echo yes)"
check "without SDN there is nothing to hold back" free "$(protect 1 user)"

# --- companion binaries ------------------------------------------------------

echo "companion binaries: only one where the unit runs it counts, and only a verified one"
COMPANION_DIR="$WORK_DIR/companions"
ELSEWHERE="$WORK_DIR/elsewhere"
mkdir -p "$COMPANION_DIR" "$ELSEWHERE"
# shellcheck disable=SC2034  # read by functions sourced from install.sh
{
  SPIRE_VERSION=1.16.1 ALLOY_VERSION=v1.17.1 SPIFFE_HELPER_VERSION=v0.11.0 COREDNS_VERSION=1.12.0
  GOARCH=amd64 ARCH=x86_64 BIN_DIR="$COMPANION_DIR" ALLOY_BIN="$COMPANION_DIR/alloy"
}
printf '#!/bin/sh\necho 1.16.1\n' > "$ELSEWHERE/spire-agent"
printf '#!/bin/sh\necho "alloy, version v1.17.1 (branch: HEAD)"\n' > "$ELSEWHERE/alloy"
printf '#!/bin/sh\necho "0.11.0"\n' > "$ELSEWHERE/spiffe-helper"
printf '#!/bin/sh\necho "CoreDNS-1.12.0"\n' > "$ELSEWHERE/coredns"
printf '#!/bin/sh\nexit 0\n' > "$ELSEWHERE/unzip"
chmod +x "$ELSEWHERE"/*
# companion <install function> <file that can't be downloaded>: the error, or
# "installed" when it went on or needed no download.
companion() {
  (
    PATH="$ELSEWHERE:$PATH"
    set -e
    curl() {
      case "$2" in *"$MISSING") return 22 ;; esac
      echo something > "$4"
    }
    MISSING="$2"
    "$1" 2>&1 && echo installed
  ) | sed 's/^error: //'
}
check "a spire-agent elsewhere on PATH is not enough" 1 \
  "$(companion install_spire_agent musl.tar.gz | grep -c '^download failed: .*musl.tar.gz (spire-agent)$')"
check "nor an Alloy" 1 "$(companion install_alloy amd64.zip | grep -c '^download failed: .*amd64.zip (alloy)$')"
check "nor a spiffe-helper" 1 \
  "$(companion install_spiffe_helper x86_64.tar.gz | grep -c '^download failed: .*x86_64.tar.gz (spiffe-helper)$')"
check "a missing Alloy checksum is an error that says so" 1 \
  "$(companion install_alloy SHA256SUMS | grep -c '^download failed: .*SHA256SUMS (alloy checksums)$')"
check "and a missing CoreDNS checksum too" 1 \
  "$(companion install_coredns .sha256 | grep -c '^download failed: .*tgz.sha256 (coredns checksum)$')"
check "a changed spiffe-helper is refused" \
  "checksum verification failed for spiffe-helper_v0.11.0_Linux-x86_64.tar.gz" \
  "$(companion install_spiffe_helper nothing | grep "^checksum")"

echo "install_firecracker: its own folder for each version, and never over the host's"
# firecracker_step [host's own Firecracker]: the step's output with a made up
# release whose checksum is taken as right.
firecracker_step() {
  (
    set -e
    log() { echo "$*"; }
    # shellcheck disable=SC2034 # install_firecracker reads them
    OS=linux GOARCH=arm64 STRATO_CONF_DIR="$COMPANION_DIR/conf" FIRECRACKER_VERSION=1.19.0
    # shellcheck disable=SC2034
    FIRECRACKER_DIR="$COMPANION_DIR/firecracker" HOST_FIRECRACKERS="$COMPANION_DIR/none ${1:-}"
    fetch() {
      local release=release-v1.19.0-aarch64 made="$COMPANION_DIR/made" program
      [ "$1" = "https://github.com/firecracker-microvm/firecracker/releases/download/v1.19.0/firecracker-v1.19.0-aarch64.tgz" ]
      mkdir -p "$made/$release"
      for program in firecracker jailer; do
        printf '#!/bin/sh\necho "%s v1.19.0"\n' "$program" > "$made/$release/$program-v1.19.0-aarch64"
      done
      tar -czf "$2" -C "$made" "$release"
    }
    [ -n "${REAL_CHECKSUM:-}" ] || sha256sum() { cat >/dev/null; }
    install_firecracker 2>&1
  ) | sed 's/^error: //'
}
mkdir -p "$COMPANION_DIR/conf" "$COMPANION_DIR/firecracker/1.16.2"
echo earlier > "$COMPANION_DIR/firecracker/1.16.2/firecracker"
check "a download with another checksum is refused" 1 \
  "$(REAL_CHECKSUM=1 firecracker_step | grep -c '^checksum verification failed for firecracker-v1.19.0-aarch64.tgz$')"
check "and leaves nothing behind" 1.16.2 "$(ls "$COMPANION_DIR/firecracker")"
check "the host's own is used instead" 1 \
  "$(firecracker_step "$ELSEWHERE/alloy" | grep -c "Using this host's own Firecracker, $ELSEWHERE/alloy,")"
echo 'firecracker_binary_path = "/opt/fc/firecracker"' > "$COMPANION_DIR/conf/config.toml"
check "and so is the one in the agent's config" 1 "$(firecracker_step | grep -c 'Leaving Firecracker to')"
check "neither installs another" 1.16.2 "$(ls "$COMPANION_DIR/firecracker")"
echo '# firecracker_binary_path = "/opt/fc/firecracker"' > "$COMPANION_DIR/conf/config.toml"
check "a host without one gets it" 1 "$(firecracker_step | grep -c 'Installed Firecracker to .*/firecracker/1.19.0$')"
check "with the jailer" "firecracker jailer" "$(cd "$COMPANION_DIR/firecracker/1.19.0" && echo *)"
check "under the name that it has without a version" "firecracker v1.19.0" \
  "$("$COMPANION_DIR/firecracker/1.19.0/firecracker")"
check "the earlier version stays" earlier "$(cat "$COMPANION_DIR/firecracker/1.16.2/firecracker")"
check "a second run downloads nothing" 1 "$(firecracker_step | grep -c 'already installed; skipping download')"
chmod -x "$COMPANION_DIR/firecracker/1.19.0/jailer"
check "a jailer that doesn't run is made up for" 1 "$(firecracker_step | grep -c 'Installed Firecracker to')"

cp "$ELSEWHERE"/{spire-agent,alloy,spiffe-helper,coredns} "$COMPANION_DIR/"
for name in spire_agent alloy spiffe_helper coredns; do
  check "an installed $name isn't downloaded again" installed "$(companion "install_$name" "")"
done
check "the pinned spiffe-helper has a checksum for both architectures" 2 \
  "$(grep -cE "^    $(sed -n 's/^SPIFFE_HELPER_VERSION="\(.*\)"$/\1/p' "$INSTALL_SH")/(x86_64|arm64)\) +expected=[0-9a-f]{64} ;;$" "$INSTALL_SH")"

# --- move_old_alloy ----------------------------------------------------------

echo "move_old_alloy: Strato's Alloy moves to its own service, and an operator's stays"
# old_alloy <unit description> <config line>: a host as an earlier installer left
# it, after the move. Prints what became of the unit and of the config.
# shellcheck disable=SC2034  # read by functions sourced from install.sh
old_alloy() {
  local root; root="$(mktemp -d "$WORK_DIR/old-alloy.XXXXXX")"
  OLD_ALLOY_UNIT_FILE="$root/alloy.service" OLD_ALLOY_CONF_DIR="$root/etc/alloy" OLD_ALLOY_DATA_DIR="$root/lib/alloy"
  ALLOY_UNIT_FILE="$root/strato-alloy.service" ALLOY_CONF_DIR="$root/etc/strato/alloy" ALLOY_DATA_DIR="$root/lib/strato/alloy"
  mkdir -p "$OLD_ALLOY_CONF_DIR" "$OLD_ALLOY_DATA_DIR/certs"
  echo positions > "$OLD_ALLOY_DATA_DIR/positions"
  printf '[Unit]\nDescription=%s\n' "$1" > "$OLD_ALLOY_UNIT_FILE"
  printf '%s\ncert_file = "%s/certs/svid.pem"\n' "$2" "$OLD_ALLOY_DATA_DIR" > "$OLD_ALLOY_CONF_DIR/config.alloy"
  (
    systemctl() { echo "$*" >> "$root/systemctl"; }
    move_old_alloy
    move_old_alloy
  )
  [ -f "$OLD_ALLOY_UNIT_FILE" ] && echo -n "unit kept, " || echo -n "unit removed, "
  [ -f "$OLD_ALLOY_CONF_DIR/config.alloy" ] && echo -n "config kept, " || echo -n "config moved, "
  grep -qsxF "cert_file = \"$ALLOY_DATA_DIR/certs/svid.pem\"" "$ALLOY_CONF_DIR/config.alloy" \
    && [ -f "$ALLOY_DATA_DIR/positions" ] && echo "in use" || echo "not in use"
}
OURS='Grafana Alloy (Strato host telemetry)'
check "Strato's own moves with its data" "unit removed, config moved, in use" \
  "$(old_alloy "$OURS" '// Written by install.sh; edit freely')"
check "also when the operator rewrote the config" "unit removed, config moved, in use" \
  "$(old_alloy "$OURS" 'url = "https://cp.example.com:8443/ingest/metrics"')"
check "a config that Strato's service took over is given back" "unit removed, config kept, not in use" \
  "$(old_alloy "$OURS" '// mine')"
check "an operator's service is left alone" "unit kept, config kept, not in use" \
  "$(old_alloy 'Vendor-agnostic OpenTelemetry Collector' '// mine')"

# --- render_spire_guest_identity_config -------------------------------------
# Enabling this widens the node's trust boundary, so absence is as important as
# the enabled rendering being exact.

echo "render_spire_guest_identity_config: explicit opt-in"
GUEST_IDENTITY_OFF="$(render_spire_guest_identity_config \
  0 strato.local hv-01 /var/run/spire/admin.sock)"
check "disabled rendering is empty" "" "$GUEST_IDENTITY_OFF"

GUEST_IDENTITY_ON="$(render_spire_guest_identity_config \
  1 strato.local hv-01 /var/run/spire/admin.sock)"
check "admin socket stays outside the Workload API directory" \
  '    admin_socket_path = "/var/run/spire/admin.sock"' \
  "$(printf '%s\n' "$GUEST_IDENTITY_ON" | grep '^[[:space:]]*admin_socket_path')"
check "delegate is the workload SVID" \
  '    authorized_delegates = ["spiffe://strato.local/agent/hv-01"]' \
  "$(printf '%s\n' "$GUEST_IDENTITY_ON" | grep '^[[:space:]]*authorized_delegates')"
check "delegate is not the node SVID" 0 \
  "$(printf '%s\n' "$GUEST_IDENTITY_ON" | grep -c 'spiffe://strato.local/node/' || true)"

echo
if [ "$FAILURES" -eq 0 ]; then
  echo "install.sh: $CASES checks passed"
else
  echo "install.sh: $FAILURES of $CASES checks FAILED" >&2
fi
exit $((FAILURES > 0))
