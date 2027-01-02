#!/usr/bin/env bash
# strato-agent install.sh — one-command hypervisor node install.
#
# Downloads the strato-agent and spire-agent binaries, installs the host
# dependencies the agent needs (QEMU and libvirtd, and OVN/OVS and FRR for SDN
# networking), attests this node to SPIRE, writes the agent config, and starts
# everything under systemd. Designed to be curled and piped:
#
#   curl -fsSL https://cp.example.com/api/agent-enrollments/install \
#     | sudo bash -s -- 'enroll_v1_...'
#
# That invocation is exactly what the Strato UI emits when you enroll a node
# (Agents -> Enroll node, or POST /api/agent-enrollments): enrollment
# prepares the node in SPIRE and hands back this command with one short-lived
# enrollment token. The wrapper fixes the control-plane origin; this installer
# redeems the token for the agent name, SPIRE join token and every other
# server-owned value. Agents authenticate after installation ONLY by SPIFFE
# X.509 SVID over mTLS — the enrollment bearer is bootstrap-only.
#
# Unless --no-telemetry, the script also installs Grafana Alloy +
# spiffe-helper, which push node metrics and journal logs to the control
# plane's telemetry ingest using the same SVID.
#
# Re-running this with a *fresh* bootstrap command re-enrolls the node: a
# changed --trust-domain or a join token this host has not already redeemed
# clears the spire-agent data dir so the node attests again under its new
# identity. Re-running the *same* command (to upgrade binaries, say) leaves the
# attested identity alone.
#
# Linux only: spire-agent, systemd, and KVM all are.
#
# Enrollment flags (normally supplied by the public wrapper above):
#   --enrollment-token TOK       Short-lived token returned by enrollment
#   --enrollment-api-url URL     Control-plane bootstrap exchange endpoint
#   --renew-credentials ID       Give an installed node a new SPIRE identity and
#                                restart its agents, changing nothing else. For
#                                a node that was offline for longer than its
#                                SPIRE certificate lasts. Uses the token from the
#                                agent's "renew credentials" action. ID is that
#                                agent's SPIFFE ID; any other host refuses. Of
#                                the flags below, only --trust-bundle applies.
#   --upgrade-spire-agent        Replace an installed node's spire-agent binary
#                                with the version pinned below and restart it,
#                                changing nothing else. Needs no token. Upgrade
#                                the SPIRE server first. Of the flags below, only
#                                --spire-version applies.
#
# Explicit bootstrap flags (legacy/manual alternative to an enrollment token):
#   --control-plane-url URL  Agent WebSocket endpoint (ws:// or wss://; always
#                            wss:// in a SPIRE deployment, since Envoy
#                            terminates mTLS in front of the control plane)
#   --agent-name NAME        The name this node was enrolled under. Must match
#                            the enrollment exactly — the control plane resolves
#                            the enrollment row by name. ASCII letters, digits,
#                            '-', '_' and '.' only.
#   --spire-join-token TOK   One-time SPIRE join token from the enrollment
#   --spire-server-address H:P  SPIRE server this node attests to
#   --trust-domain TD        SPIFFE trust domain (default: strato.local)
#
# Optional flags:
#   --version VERSION        Release tag to install (default: latest; the command
#                            from Strato's UI passes the control plane's version)
#   --repo OWNER/NAME        GitHub repository to fetch from (default: samcat116/strato)
#   --bin-dir DIR            Where to install binaries (default: /usr/local/bin)
#   --network-mode MODE      ovn | user — which deps to install/require (default: ovn)
#   --strato-agent-bin PATH  Use an existing binary instead of downloading one
#   --host-memory-profile PATH  Opt-in host memory JSON profile (requires systemd)
#   --host-memory-tool PATH     Reviewed host-memory-profile.py from this release
#   --no-deps                Do not install host packages (still checks them), and
#                            leave their automatic updates alone. For a system
#                            other than Ubuntu 26.04 or newer
#   --ceph-cluster           Also install what this host needs to run a part of
#                            its site's Ceph cluster (cephadm, Podman, LVM2,
#                            chrony, an SSH server)
#   --no-libvirt-config      Install libvirt but leave /etc/libvirt/qemu.conf
#                            alone (for hosts whose config is managed by
#                            configuration management)
#   --no-systemd             Do not install/enable systemd units
#   --skip-preflight         Skip the host dependency summary
#   --sandbox-guest          Also install what this host needs to run sandboxes:
#                            the guest base image (kernel + init) and Firecracker
#                            (Linux only, needs /dev/kvm). A Firecracker that the
#                            host already has is used and stays as it is
#   -h, --help               Show this help
#
# Uplink of a host at a BGP site (all but --uplink-loopback6 go together):
#   --uplink-link IF[=ADDRESS]  A link to an upstream router; repeat for each.
#                               With the router's address, peer with that instead
#                               of over the link itself (BGP unnumbered)
#   --uplink-loopback ADDRESS   This host's own IPv4 address, announced over BGP
#   --uplink-loopback6 ADDRESS  The same for IPv6 (optional)
#   --uplink-as-number N        The site's AS number
#                            They give FRR a first config, so this host is
#                            connected after a reboot before the agent has
#                            reached the control plane. An FRR config that
#                            Strato didn't write is left alone.
#
# SPIRE / telemetry tuning:
#   --trust-bundle PATH           SPIRE trust bundle PEM. Without it the agent
#                                 uses insecure_bootstrap (TOFU) — fine for labs,
#                                 not for hostile networks.
#   --enable-guest-identity       Enable SPIRE delegated identity for guests.
#                                 This is a node-level trust grant and is off by
#                                 default.
#   --control-plane-spiffe-id ID  SPIFFE ID the control plane's TLS certificate
#                                 must present; the agent refuses any other
#                                 identity, even bundle-signed ones (issue #552).
#                                 Default: spiffe://<trust-domain>/control-plane,
#                                 which both supported deployments provision.
#   --no-telemetry                Skip Alloy/spiffe-helper (host metrics + logs)
#   --ingest-url URL              Telemetry ingest origin (default: derived from
#                                 the control-plane URL, e.g. https://cp:8443)
#   --spire-version V             spire-agent release (default: pinned below)
#   --alloy-version V             Grafana Alloy release (default: pinned below)
#   --spiffe-helper-version V     spiffe-helper release (default: pinned below)
#
# Running this again on a host keeps what its earlier options chose, from
# /etc/strato/host-setup.conf. An option given now replaces the earlier choice.
#   --reset-options               Forget the earlier choices: start from the
#                                 defaults above and the options given now

set -euo pipefail

CONTROL_PLANE_URL=""
AGENT_NAME=""
ENROLLMENT_TOKEN=""
ENROLLMENT_API_URL=""
EXPLICIT_BOOTSTRAP_VALUES=0
RENEW_IDENTITY=""
UPGRADE_SPIRE_AGENT=0
VERSION="latest"
REPO="samcat116/strato"
BIN_DIR="/usr/local/bin"
NETWORK_MODE="ovn"
STRATO_AGENT_BIN=""
INSTALL_DEPS=1
USE_SYSTEMD=1
RUN_PREFLIGHT=1
INSTALL_SANDBOX_GUEST=0
CEPH_CLUSTER=0
CONFIGURE_LIBVIRT=1
HOST_MEMORY_PROFILE=""
HOST_MEMORY_TOOL=""
UPLINK_LINKS=()
UPLINK_LOOPBACK=""
UPLINK_LOOPBACK6=""
UPLINK_AS_NUMBER=""

# The account strato-agent.service runs as, and therefore the uid libvirt must
# hand VM disks and sockets to (see configure_libvirt_conf below). Root: the default
# storage/config/SPIRE paths are root-owned, the SPIRE workload selector the
# control plane provisions is `unix:uid:0`, and the agent manages TAP devices,
# netlink and ovs-vsctl. Running unprivileged is a supported but manual
# configuration (docs/deployment/agents.md#privileges); this variable is the one
# place that assumption is written down.
AGENT_USER="root"

# Hypervisor nodes need libvirt >= 11.5: internal snapshots of UEFI VMs (how
# checkpoint/restore works) arrived in 10.9, and 11.2-11.3 carry a revert
# regression fixed in 11.5. Ubuntu 24.04 ships 10.0.0 and is therefore not a
# supported hypervisor host; 26.04 ships 12.0.0.
LIBVIRT_MIN_VERSION="11.5.0"
# Local QEMU disks retain the 11.5 floor above. Libvirt learned the
# `pool/namespace/image` source name required by project-scoped RBD in 11.6;
# the agent's Ceph dependency probe keeps that capability dark on a reachable
# older daemon, while a host with no libvirt can still serve Firecracker/krbd.
LIBVIRT_NAMESPACED_RBD_MIN_VERSION="11.6.0"
LIBVIRT_QEMU_CONF=/etc/libvirt/qemu.conf
LIBVIRT_APPARMOR_DIR=/etc/apparmor.d

# SPIRE / telemetry. Versions are pinned for reproducible installs: SPIRE
# matches the SPIRE server's version (deploy/compose/docker-compose.yml);
# bump Alloy/spiffe-helper deliberately, checking their release notes. A new
# spiffe-helper also needs its checksums in install_spiffe_helper.
JOIN_TOKEN=""
SPIRE_SERVER_ADDRESS=""
TRUST_DOMAIN="strato.local"
TRUST_BUNDLE=""
CONTROL_PLANE_SPIFFE_ID=""
ENABLE_GUEST_IDENTITY=0
INSTALL_TELEMETRY=1
INGEST_URL=""
SPIRE_VERSION="1.16.1"
ALLOY_VERSION="v1.17.1"
SPIFFE_HELPER_VERSION="v0.11.0"
COREDNS_VERSION="1.12.0"
TAYGA_VERSION="0.9.7"
# Before a new one, run the sandbox tests with snapshots from this one.
FIRECRACKER_VERSION="1.19.0"

STRATO_CONF_DIR=/etc/strato
STRATO_STATE_DIR=/var/lib/strato
ENROLLMENT_CACHE_FILE="$STRATO_STATE_DIR/enrollment-bootstrap-v1"
AGENT_NAME_FILE="$STRATO_STATE_DIR/agent-name"
CONFIG_FILE="$STRATO_CONF_DIR/config.toml"
HOST_SETUP_FILE="$STRATO_CONF_DIR/host-setup.conf"
UNIT_FILE=/etc/systemd/system/strato-agent.service
SPIRE_UNIT_FILE=/etc/systemd/system/spire-agent.service

SPIRE_CONF_DIR=/etc/spire
SPIRE_DATA_DIR=/var/lib/spire/agent
SPIRE_RUNTIME_DIR=/var/run/spire
SPIRE_SOCKET_DIR="$SPIRE_RUNTIME_DIR/sockets"
SPIRE_SOCKET="$SPIRE_SOCKET_DIR/workload.sock"
SPIRE_ADMIN_SOCKET="$SPIRE_RUNTIME_DIR/admin.sock"
# Names and places of our own, so that an Alloy the operator already runs, from
# Grafana's package for example, keeps its service, config, binary and port.
ALLOY_BIN=/usr/local/lib/strato/alloy
ALLOY_CONF_DIR="$STRATO_CONF_DIR/alloy"
ALLOY_DATA_DIR="$STRATO_STATE_DIR/alloy"
ALLOY_CERT_DIR="$ALLOY_DATA_DIR/certs"
ALLOY_UNIT_FILE=/etc/systemd/system/strato-alloy.service
ALLOY_HTTP_ADDRESS="127.0.0.1:12346"
# What this script used before that. See move_old_alloy.
OLD_ALLOY_CONF_DIR=/etc/alloy
OLD_ALLOY_DATA_DIR=/var/lib/alloy
OLD_ALLOY_UNIT_FILE=/etc/systemd/system/alloy.service
HELPER_CONF_DIR=/etc/spiffe-helper

NEEDRESTART_CONF_DIR=/etc/needrestart/conf.d
APT_CONF_DIR=/etc/apt/apt.conf.d

log() { echo "==> $*"; }
warn() { echo "warning: $*" >&2; }
die() { echo "error: $*" >&2; exit 1; }

# --- choices from earlier runs -----------------------------------------------
# A host keeps the choices it was first set up with, so that running this again
# doesn't bring back what an option left out. HOST_SETUP_FILE holds them as
# `key = value` lines. strato-agent reads it too, to tell what a newer release
# would change here (HostSetupOptions.swift).

DEFAULT_REPO="$REPO"
PINNED_SPIRE_VERSION="$SPIRE_VERSION"
# The versions and the repository that an option chose, now or earlier. The others
# aren't written down, because a later release can have another default.
CHOSEN_REPO=""
CHOSEN_SPIRE_VERSION=""
CHOSEN_ALLOY_VERSION=""
CHOSEN_SPIFFE_HELPER_VERSION=""
EARLIER_CHOICES=""
EARLIER_SANDBOX_GUEST=0
EARLIER_TRUST_BUNDLE=0
# The release that last finished setting this host up.
APPLIED_VERSION=""

yes_no() { if [ "$1" -eq 1 ]; then echo yes; else echo no; fi; }

# holds <command...>: yes when the command succeeds, otherwise no
holds() { if "$@" >/dev/null 2>&1; then echo yes; else echo no; fi; }

# The choices of a host that was set up before they were written down. Nothing
# when this script didn't set the host up. HostSetupOptions.derived does the same.
derive_choices() {
  local spire_conf="$SPIRE_CONF_DIR/agent.conf" mode repo spire_bin=""
  [ -f "$CONFIG_FILE" ] && [ ! -L "$CONFIG_FILE" ] || return 0
  grep -qs '^[[:space:]]*join_token[[:space:]]*=' "$spire_conf" || return 0

  mode="$(sed -n 's/^[[:space:]]*network_mode[[:space:]]*=[[:space:]]*"\(.*\)".*/\1/p' "$CONFIG_FILE" | tail -1)"
  [ ! -f "$SPIRE_UNIT_FILE" ] || spire_bin="$(sed -n 's/^ExecStart=\([^ ]*\).*/\1/p' "$SPIRE_UNIT_FILE" | tail -1)"
  echo "mode = managed"
  echo "network_mode = ${mode:-ovn}"
  echo "bin_dir = $(dirname "${spire_bin:-/usr/local/bin/spire-agent}")"
  echo "packages = $(holds package_installed libvirt-daemon-system)"
  echo "libvirt_config = $(if [ -f "$LIBVIRT_QEMU_CONF" ]; then
    holds grep '^[[:space:]]*user[[:space:]]*=[[:space:]]*"root"' "$LIBVIRT_QEMU_CONF"; else echo yes; fi)"
  echo "systemd = $(holds test -f "$SPIRE_UNIT_FILE")"
  echo "ceph_cluster = $(holds package_installed cephadm)"
  echo "sandbox_guest = $(holds test -f "$STRATO_STATE_DIR/sandbox/guest/guest.json")"
  echo "guest_identity = $(holds grep '^[[:space:]]*admin_socket_path[[:space:]]*=' "$spire_conf")"
  # The programs are installed before the services, so an installation that
  # stopped in between still counts.
  echo "telemetry = $(if [ -f "$ALLOY_UNIT_FILE" ] || [ -f "$ALLOY_BIN" ]; then echo yes; else
    holds grep -xF 'Description=Grafana Alloy (Strato host telemetry)' "$OLD_ALLOY_UNIT_FILE"; fi)"
  echo "trust_bundle = $(holds grep '^[[:space:]]*trust_bundle_path[[:space:]]*=' "$spire_conf")"
  repo="$(sed -n 's|^Documentation=https://github.com/\(.*\)/blob/.*|\1|p' "$UNIT_FILE" 2>/dev/null | tail -1)"
  if [ -n "$repo" ] && [ "$repo" != "$DEFAULT_REPO" ]; then echo "repository = $repo"; fi
}

package_installed() {
  [ "$(dpkg-query -W -f '${db:Status-Status}' "$1" 2>/dev/null)" = installed ]
}

# earlier_choice <key>
earlier_choice() {
  printf '%s\n' "$EARLIER_CHOICES" \
    | sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\(.*[^[:space:]]\)[[:space:]]*\$/\1/p" | tail -1
}

# take_choice <variable> <key>: keeps the variable's value without such a line
take_choice() {
  local value; value="$(earlier_choice "$2")"
  [ -z "$value" ] || printf -v "$1" '%s' "$value"
}

# The same for a yes or no, which the variable holds as 1 or 0.
take_yes_no() {
  local value; value="$(earlier_choice "$2")"
  case "$value" in
    yes) printf -v "$1" 1 ;;
    no)  printf -v "$1" 0 ;;
    "")  ;;
    *)   die "$2 in $HOST_SETUP_FILE must be yes or no (got '$value')" ;;
  esac
}

load_earlier_choices() {
  if [ -f "$HOST_SETUP_FILE" ]; then
    EARLIER_CHOICES="$(cat "$HOST_SETUP_FILE")"
  else
    EARLIER_CHOICES="$(derive_choices)"
  fi
  [ -n "$EARLIER_CHOICES" ] || return 0
  take_choice NETWORK_MODE network_mode
  take_choice BIN_DIR bin_dir
  take_yes_no INSTALL_DEPS packages
  take_yes_no CONFIGURE_LIBVIRT libvirt_config
  take_yes_no USE_SYSTEMD systemd
  take_yes_no CEPH_CLUSTER ceph_cluster
  take_yes_no EARLIER_SANDBOX_GUEST sandbox_guest
  take_yes_no ENABLE_GUEST_IDENTITY guest_identity
  take_yes_no INSTALL_TELEMETRY telemetry
  take_yes_no EARLIER_TRUST_BUNDLE trust_bundle
  take_choice INGEST_URL ingest_url
  take_choice CHOSEN_REPO repository
  take_choice CHOSEN_SPIRE_VERSION spire_version
  take_choice CHOSEN_ALLOY_VERSION alloy_version
  take_choice CHOSEN_SPIFFE_HELPER_VERSION spiffe_helper_version
  [ -z "$CHOSEN_REPO" ] || REPO=$CHOSEN_REPO
  [ -z "$CHOSEN_SPIRE_VERSION" ] || SPIRE_VERSION=$CHOSEN_SPIRE_VERSION
  [ -z "$CHOSEN_ALLOY_VERSION" ] || ALLOY_VERSION=$CHOSEN_ALLOY_VERSION
  [ -z "$CHOSEN_SPIFFE_HELPER_VERSION" ] || SPIFFE_HELPER_VERSION=$CHOSEN_SPIFFE_HELPER_VERSION
  take_choice APPLIED_VERSION applied_version
  # The first run's file may be gone. This is where it was copied to.
  [ "$EARLIER_TRUST_BUNDLE" -eq 0 ] || TRUST_BUNDLE="$SPIRE_CONF_DIR/bundle.pem"
}

# choice_line <key> <value>: no line without a value
choice_line() {
  if [ -n "$2" ]; then echo "$1 = $2"; fi
}

save_choices() {
  local tmp known trust_bundle=0 sandbox_guest="$EARLIER_SANDBOX_GUEST"
  known="mode|network_mode|bin_dir|packages|libvirt_config|systemd|ceph_cluster|sandbox_guest|guest_identity"
  known="$known|telemetry|trust_bundle|ingest_url|repository|spire_version|alloy_version|spiffe_helper_version"
  known="$known|applied_version"
  [ -z "$TRUST_BUNDLE" ] || trust_bundle=1
  [ "$INSTALL_SANDBOX_GUEST" -eq 0 ] || sandbox_guest=1
  install -d "$STRATO_CONF_DIR"
  tmp="$(mktemp "$HOST_SETUP_FILE.XXXXXX")"
  {
    echo "# How this host was set up. Strato's installer and strato-agent keep these"
    echo "# choices when they set the host up again. You can change them here."
    choice_line mode "$(earlier_choice mode | grep . || echo managed)"
    choice_line network_mode "$NETWORK_MODE"
    choice_line bin_dir "$BIN_DIR"
    choice_line packages "$(yes_no "$INSTALL_DEPS")"
    choice_line libvirt_config "$(yes_no "$CONFIGURE_LIBVIRT")"
    choice_line systemd "$(yes_no "$USE_SYSTEMD")"
    choice_line ceph_cluster "$(yes_no "$CEPH_CLUSTER")"
    choice_line sandbox_guest "$(yes_no "$sandbox_guest")"
    choice_line guest_identity "$(yes_no "$ENABLE_GUEST_IDENTITY")"
    choice_line telemetry "$(yes_no "$CHOSE_TELEMETRY")"
    choice_line trust_bundle "$(yes_no "$trust_bundle")"
    choice_line ingest_url "$INGEST_URL"
    choice_line repository "$CHOSEN_REPO"
    choice_line spire_version "$CHOSEN_SPIRE_VERSION"
    choice_line alloy_version "$CHOSEN_ALLOY_VERSION"
    choice_line spiffe_helper_version "$CHOSEN_SPIFFE_HELPER_VERSION"
    choice_line applied_version "$APPLIED_VERSION"
    # What a newer release wrote.
    printf '%s\n' "$EARLIER_CHOICES" | grep -vE "^[[:space:]]*(#|\$|($known)[[:space:]]*=)" || true
  } > "$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$HOST_SETUP_FILE"
}

case " $* " in
  *" --reset-options "*|*" --renew-credentials "*|*" -h "*|*" --help "*) ;;
  *" --upgrade-spire-agent "*)
    load_earlier_choices
    # Upgrading is choosing: the version given now, or else the pinned one.
    SPIRE_VERSION=$PINNED_SPIRE_VERSION
    CHOSEN_SPIRE_VERSION=""
    ;;
  *)
    load_earlier_choices
    if [ -n "$EARLIER_CHOICES" ]; then
      log "Keeping the choices this host was set up with (--reset-options forgets them):"
      printf '%s\n' "$EARLIER_CHOICES" | sed -n '/^[^#]/s/^/      /p'
    fi
    ;;
esac

while [ $# -gt 0 ]; do
  case "$1" in
    --enrollment-token)   ENROLLMENT_TOKEN="$2"; shift 2 ;;
    --enrollment-api-url) ENROLLMENT_API_URL="$2"; shift 2 ;;
    --renew-credentials)  RENEW_IDENTITY="$2"; shift 2 ;;
    --upgrade-spire-agent) UPGRADE_SPIRE_AGENT=1; shift ;;
    --control-plane-url) CONTROL_PLANE_URL="$2"; EXPLICIT_BOOTSTRAP_VALUES=1; shift 2 ;;
    --agent-name)       AGENT_NAME="$2"; EXPLICIT_BOOTSTRAP_VALUES=1; shift 2 ;;
    --version)          VERSION="$2"; shift 2 ;;
    --repo)             REPO="$2"; CHOSEN_REPO="$2"; shift 2 ;;
    --bin-dir)          BIN_DIR="$2"; shift 2 ;;
    --network-mode)     NETWORK_MODE="$2"; shift 2 ;;
    --strato-agent-bin) STRATO_AGENT_BIN="$2"; shift 2 ;;
    --host-memory-profile) HOST_MEMORY_PROFILE="$2"; shift 2 ;;
    --host-memory-tool) HOST_MEMORY_TOOL="$2"; shift 2 ;;
    --uplink-link)      UPLINK_LINKS+=("$2"); shift 2 ;;
    --uplink-loopback)  UPLINK_LOOPBACK="$2"; shift 2 ;;
    --uplink-loopback6) UPLINK_LOOPBACK6="$2"; shift 2 ;;
    --uplink-as-number) UPLINK_AS_NUMBER="$2"; shift 2 ;;
    --no-deps)          INSTALL_DEPS=0; shift ;;
    --ceph-cluster)     CEPH_CLUSTER=1; shift ;;
    --no-libvirt-config) CONFIGURE_LIBVIRT=0; shift ;;
    --no-systemd)       USE_SYSTEMD=0; shift ;;
    --skip-preflight)   RUN_PREFLIGHT=0; shift ;;
    --sandbox-guest)    INSTALL_SANDBOX_GUEST=1; shift ;;
    --spire-join-token)      JOIN_TOKEN="$2"; EXPLICIT_BOOTSTRAP_VALUES=1; shift 2 ;;
    --spire-server-address)  SPIRE_SERVER_ADDRESS="$2"; EXPLICIT_BOOTSTRAP_VALUES=1; shift 2 ;;
    --trust-domain)          TRUST_DOMAIN="$2"; EXPLICIT_BOOTSTRAP_VALUES=1; shift 2 ;;
    --trust-bundle)          TRUST_BUNDLE="$2"; EARLIER_TRUST_BUNDLE=0; shift 2 ;;
    --enable-guest-identity) ENABLE_GUEST_IDENTITY=1; shift ;;
    --control-plane-spiffe-id) CONTROL_PLANE_SPIFFE_ID="$2"; EXPLICIT_BOOTSTRAP_VALUES=1; shift 2 ;;
    --no-telemetry)          INSTALL_TELEMETRY=0; shift ;;
    --ingest-url)            INGEST_URL="$2"; shift 2 ;;
    --spire-version)         SPIRE_VERSION="${2#v}"; CHOSEN_SPIRE_VERSION="$SPIRE_VERSION"; shift 2 ;;
    --alloy-version)         ALLOY_VERSION="$2"; CHOSEN_ALLOY_VERSION="$2"; shift 2 ;;
    --spiffe-helper-version) SPIFFE_HELPER_VERSION="$2"; CHOSEN_SPIFFE_HELPER_VERSION="$2"; shift 2 ;;
    --reset-options)         shift ;;
    -h|--help)          grep '^#' "$0" | cut -c 3-; exit 0 ;;
    *)                  die "unknown option: $1 (see --help)" ;;
  esac
done

CHOSE_TELEMETRY="$INSTALL_TELEMETRY"

# Agent-only main prereleases have no sandbox guest assets. Reject before
# redeeming enrollment or changing the host, rather than failing halfway through.
if [[ "$VERSION" =~ ^main-[0-9a-f]{12}$ ]]; then
  [ "$INSTALL_SANDBOX_GUEST" -eq 0 ] \
    || die "--sandbox-guest is unavailable for agent-only main prereleases; add --version with a release (vX.Y.Z), which has them"
  [ "$EARLIER_SANDBOX_GUEST" -eq 0 ] \
    || log "Keeping the sandbox guest image this host has, because main prereleases come without one"
elif [ "$EARLIER_SANDBOX_GUEST" -eq 1 ]; then
  INSTALL_SANDBOX_GUEST=1
fi

# These end up in the agent's config, which checks what they mean. Here they only
# have to be complete and safe to write between quotes. Checked before the
# enrollment token is used up.
check_uplink_flags() {
  [ "${#UPLINK_LINKS[@]}" -gt 0 ] || [ -n "$UPLINK_LOOPBACK$UPLINK_LOOPBACK6$UPLINK_AS_NUMBER" ] || return 0
  [ "$NETWORK_MODE" = "ovn" ] || die "the --uplink flags need --network-mode ovn"
  if [ "${#UPLINK_LINKS[@]}" -eq 0 ] || [ -z "$UPLINK_LOOPBACK" ] || [ -z "$UPLINK_AS_NUMBER" ]; then
    die "--uplink-link, --uplink-loopback and --uplink-as-number go together"
  fi
  local value
  for value in "${UPLINK_LINKS[@]}" "$UPLINK_LOOPBACK" "$UPLINK_LOOPBACK6"; do
    case "$value" in
      *[!A-Za-z0-9._:@=-]*) die "'$value' is not a valid link or address" ;;
    esac
  done
  case "$UPLINK_AS_NUMBER" in
    *[!0-9]*|0) die "--uplink-as-number must be a number (got '$UPLINK_AS_NUMBER')" ;;
  esac
}

check_uplink_flags

case "$NETWORK_MODE" in
  ovn|user) ;;
  *) die "--network-mode must be 'ovn' or 'user' (got '$NETWORK_MODE')" ;;
esac

decode_bootstrap_value() {
  local decoded
  if decoded="$(printf '%s' "$1" | base64 --decode 2>/dev/null)"; then
    printf '%s' "$decoded"
  elif decoded="$(printf '%s' "$1" | base64 -D 2>/dev/null)"; then
    # BSD base64 (useful when exercising the parser from a macOS dev host).
    printf '%s' "$decoded"
  else
    die "the control plane returned malformed bootstrap configuration"
  fi
}

redeem_enrollment() {
  [ "$EXPLICIT_BOOTSTRAP_VALUES" -eq 0 ] \
    || die "--enrollment-token cannot be combined with explicit agent, SPIRE, or control-plane values"
  [ -n "$ENROLLMENT_API_URL" ] \
    || die "--enrollment-api-url is required with --enrollment-token (use the install command returned by Strato)"
  case "$ENROLLMENT_API_URL" in
    https://*|http://localhost:*|http://127.0.0.1:*|http://localhost/*|http://127.0.0.1/*) ;;
    *) die "--enrollment-api-url must use HTTPS (plain HTTP is allowed only for localhost)" ;;
  esac

  local response fetched_from_server=0
  response="$(mktemp /tmp/strato-agent-bootstrap.XXXXXX)"
  chmod 600 "$response"
  log "Fetching server-selected enrollment configuration"
  if curl -fsS -X POST \
      -H "Authorization: Bearer ${ENROLLMENT_TOKEN}" \
      -H 'Accept: application/vnd.strato.agent-bootstrap.v1' \
      "$ENROLLMENT_API_URL" -o "$response"; then
    fetched_from_server=1
  elif [ -f "$ENROLLMENT_CACHE_FILE" ]; then
    local cached_token
    IFS= read -r cached_token < "$ENROLLMENT_CACHE_FILE"
    if [ "$cached_token" != "$ENROLLMENT_TOKEN" ]; then
      rm -f "$response"
      die "the enrollment token was rejected and this host's cached enrollment belongs to another token"
    fi
    tail -n +2 "$ENROLLMENT_CACHE_FILE" > "$response"
    warn "the bootstrap exchange was unavailable or already consumed; resuming from this host's root-only cache"
  else
    rm -f "$response"
    die "the enrollment token was rejected or the control plane could not issue bootstrap configuration"
  fi

  local -a fields
  mapfile -t fields < "$response"
  rm -f "$response"
  [ "${#fields[@]}" -eq 7 ] && [ "${fields[0]}" = "STRATO_AGENT_BOOTSTRAP_V1" ] \
    || die "the control plane returned an unsupported bootstrap response"

  CONTROL_PLANE_URL="$(decode_bootstrap_value "${fields[1]}")"
  AGENT_NAME="$(decode_bootstrap_value "${fields[2]}")"
  JOIN_TOKEN="$(decode_bootstrap_value "${fields[3]}")"
  SPIRE_SERVER_ADDRESS="$(decode_bootstrap_value "${fields[4]}")"
  TRUST_DOMAIN="$(decode_bootstrap_value "${fields[5]}")"
  CONTROL_PLANE_SPIFFE_ID="$(decode_bootstrap_value "${fields[6]}")"

  # The server issues exactly one join credential. Persist that winning bundle
  # with the consumed bearer so rerunning the same command on this host reuses
  # it instead of asking the control plane to mint an independent credential.
  # This is recovery state, not an authentication path: another host has no
  # access to this root-owned file, and the server rejects every replay.
  if [ "$fetched_from_server" -eq 1 ]; then
    local cache_tmp=""
    if install -d "$STRATO_STATE_DIR" \
        && cache_tmp="$(mktemp "${ENROLLMENT_CACHE_FILE}.XXXXXX")"; then
      chmod 600 "$cache_tmp"
      {
        printf '%s\n' "$ENROLLMENT_TOKEN"
        printf '%s\n' "${fields[@]}"
      } > "$cache_tmp"
      mv -f "$cache_tmp" "$ENROLLMENT_CACHE_FILE"
    else
      [ -z "$cache_tmp" ] || rm -f "$cache_tmp"
      warn "could not persist the root-only bootstrap cache; this install cannot be resumed with the consumed token"
    fi
  fi
}

# The name this node was installed under: from its unit, or, where another
# supervisor runs the agent, from what an earlier install recorded.
installed_agent_name() {
  local name="" line
  if [ -f "$UNIT_FILE" ]; then
    name="$(sed -n 's/^ExecStart=.*--agent-id[= ]\([A-Za-z0-9._-]*\).*/\1/p' "$UNIT_FILE" | head -1)"
  fi
  if [ -z "$name" ] && [ -f "$AGENT_NAME_FILE" ]; then
    name="$(head -1 "$AGENT_NAME_FILE")"
  fi
  if [ -z "$name" ] && [ -f "$ENROLLMENT_CACHE_FILE" ]; then
    # The token, the format marker and the URL come before the name.
    line="$(sed -n 4p "$ENROLLMENT_CACHE_FILE")"
    name="$(decode_bootstrap_value "$line")"
  fi
  printf '%s' "$name"
}

# Redeeming the token withdraws the named node's current identity, so refuse
# everything this host can't go through with before that.
preflight_renewal() {
  local conf="$SPIRE_CONF_DIR/agent.conf" name td
  [ -n "$ENROLLMENT_TOKEN" ] \
    || die "--renew-credentials needs the command from the agent's \"renew credentials\" action"
  [ "$(id -u)" -eq 0 ] || die "--renew-credentials must run as root"
  [ -f "$conf" ] && [ -f "$CONFIG_FILE" ] \
    || die "no Strato agent is installed here ($conf and $CONFIG_FILE are expected); run this on the node being renewed"
  grep -q '^[[:space:]]*join_token[[:space:]]*=' "$conf" \
    || die "$conf has no join_token setting; it was not written by this installer"
  [ -z "$TRUST_BUNDLE" ] || [ -f "$TRUST_BUNDLE" ] || die "trust bundle not found: $TRUST_BUNDLE"

  name="$(installed_agent_name)"
  [ -n "$name" ] \
    || die "can't tell which agent this host runs. If it is the one being renewed, write its name to $AGENT_NAME_FILE and run this again"
  td="$(sed -n 's/^[[:space:]]*trust_domain[[:space:]]*=[[:space:]]*"\(.*\)".*/\1/p' "$conf" | head -1)"
  [ "spiffe://$td/agent/$name" = "$RENEW_IDENTITY" ] \
    || die "this node is spiffe://$td/agent/$name, but the command is for $RENEW_IDENTITY; run it there"
}

# Every install is a SPIFFE install: the node attests to the SPIRE server and
# the agent authenticates to the control plane with its SVID (mTLS). There is
# no other agent auth path, so all of these are required rather than optional.
check_bootstrap_values() {
  [ -n "$CONTROL_PLANE_URL" ] || die "--control-plane-url is required (from the enrollment's bootstrap command)"
  [ -n "$AGENT_NAME" ]        || die "--agent-name is required (must match the name the node was enrolled under)"
  [ -n "$JOIN_TOKEN" ]        || die "--spire-join-token is required (from the enrollment's bootstrap command)"
  [ -n "$SPIRE_SERVER_ADDRESS" ] || die "--spire-server-address is required (the SPIRE server this node attests to)"
  [ -n "$TRUST_DOMAIN" ]      || die "--trust-domain must not be empty"

  case "$CONTROL_PLANE_URL" in
    ws://*|wss://*) ;;
    *) die "--control-plane-url must start with ws:// or wss:// (got '$CONTROL_PLANE_URL')" ;;
  esac
  case "$CONTROL_PLANE_URL" in
    ws://*) warn "--control-plane-url is ws:// (no TLS); mTLS agent auth needs wss://" ;;
  esac

  # Mirrors the control plane's own validation, so a bad name fails here rather
  # than after the whole install with an opaque registration rejection.
  case "$AGENT_NAME" in
    *[!A-Za-z0-9._-]*|"") die "--agent-name must be ASCII letters, digits, '-', '_' or '.' (got '$AGENT_NAME')" ;;
  esac
}

# --- platform detection ------------------------------------------------------

uname_s="$(uname -s)"
uname_m="$(uname -m)"
case "$uname_s" in
  Linux)  OS=linux ;;
  Darwin)
    die "macOS is not a supported agent platform: agents authenticate only by SPIFFE SVID, and spire-agent, systemd, and KVM are all Linux-only. Run agents on a Linux hypervisor host."
    ;;
  *)      die "unsupported OS: $uname_s (Linux only)" ;;
esac
case "$uname_m" in
  x86_64|amd64)  ARCH=x86_64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *)             die "unsupported architecture: $uname_m" ;;
esac
ASSET="strato-${OS}-${ARCH}.tar.gz"
# Main prereleases contain the agent only; stable bundles retain their names.
if [[ "$VERSION" =~ ^main-[0-9a-f]{12}$ ]]; then
  ASSET="strato-agent-${OS}-${ARCH}.tar.gz"
fi
# spire/alloy release assets use Go arch names; spiffe-helper uses uname-style.
GOARCH=$([ "$ARCH" = "x86_64" ] && echo amd64 || echo arm64)
log "Detected host: ${OS}/${ARCH}"

# Telemetry runs as systemd units and reads journald, so it is the one piece
# that --no-systemd cannot carry. The SVID it authenticates with is always
# present now that every install is a SPIFFE install.
if [ "$INSTALL_TELEMETRY" -eq 1 ] && [ "$USE_SYSTEMD" -eq 0 ]; then
  warn "telemetry (Alloy) requires systemd; skipping — re-run without --no-systemd to enable it"
  INSTALL_TELEMETRY=0
fi

# --- checks before the enrollment token is used -------------------------------
# The control plane accepts the token once, and only this host can use what it
# returned. So everything that can already be known to stop the install comes
# first.

[ "$(id -u)" -eq 0 ] || die "must run as root: add sudo before bash in the install command"

if [ -n "$RENEW_IDENTITY" ]; then
  preflight_renewal
fi

if [ "$UPGRADE_SPIRE_AGENT" -eq 1 ]; then
  [ -z "$ENROLLMENT_TOKEN$RENEW_IDENTITY" ] && [ "$EXPLICIT_BOOTSTRAP_VALUES" -eq 0 ] \
    || die "--upgrade-spire-agent takes no token and no bootstrap values"
fi

# version_ge <have> <want> — dotted numeric comparison (11.5 >= 11.5.0).
version_ge() {
  case "$1$2" in
    *[!0-9.]*|"") return 1 ;;
  esac
  local i have want h w
  IFS=. read -r -a have <<< "$1"
  IFS=. read -r -a want <<< "$2"
  for i in 0 1 2; do
    h="${have[i]:-0}"
    w="${want[i]:-0}"
    [ "$h" -gt "$w" ] && return 0
    [ "$h" -lt "$w" ] && return 1
  done
  return 0
}

# The base URL of the release that --version names.
release_url() {
  if [ "$VERSION" = "latest" ]; then
    echo "https://github.com/${REPO}/releases/latest/download"
  else
    echo "https://github.com/${REPO}/releases/download/${VERSION}"
  fi
}

# What the flags name has to be on this host.
check_flag_files() {
  [ -z "$TRUST_BUNDLE" ] || [ -f "$TRUST_BUNDLE" ] || die "trust bundle not found: $TRUST_BUNDLE"
  [ -z "$STRATO_AGENT_BIN" ] || [ -x "$STRATO_AGENT_BIN" ] \
    || die "--strato-agent-bin '$STRATO_AGENT_BIN' is not an executable file"
  if [ -n "$HOST_MEMORY_PROFILE" ]; then
    [ "$USE_SYSTEMD" -eq 1 ] || die "host memory profile requires systemd"
    [ -f "$HOST_MEMORY_PROFILE" ] || die "host memory profile does not exist"
    [ -f "$HOST_MEMORY_TOOL" ] || die "--host-memory-tool must name the reviewed host-memory-profile.py"
    command -v python3 >/dev/null || die "host memory profile requires python3"
  elif [ -n "$HOST_MEMORY_TOOL" ]; then
    die "--host-memory-tool requires --host-memory-profile"
  fi
}

# Whether this system can give the agent the packages it needs. libvirt decides
# that: it is the one with a version floor that supported-looking systems miss.
# With --no-deps the packages are the operator's, and the summary at the end of
# the install reports what is missing.
check_host_packages() {
  [ "$INSTALL_DEPS" -eq 1 ] || return 0
  command -v apt-get >/dev/null 2>&1 \
    || die "this installer gets host packages from apt, on Ubuntu 26.04 or newer. On another system, install them yourself (docs/deployment/agents.md, \"Host requirements\") and add --no-deps"
  log "Checking which packages apt offers"
  DEBIAN_FRONTEND=noninteractive apt-get -q update \
    || warn "apt-get update failed; going on with the package lists this host has"
  local offered upstream
  offered="$(LC_ALL=C apt-cache policy libvirt-daemon-system 2>/dev/null \
    | sed -n 's/^[[:space:]]*Candidate:[[:space:]]*//p' | head -1)"
  # 1:12.0.0-1ubuntu5 is version 12.0.0.
  upstream="$(printf '%s' "$offered" | sed -e 's/^[0-9]*://' -e 's/^\([0-9.]*[0-9]\).*/\1/')"
  version_ge "$upstream" "$LIBVIRT_MIN_VERSION" \
    || die "apt offers libvirt ${offered:-(none)} here, and Strato needs $LIBVIRT_MIN_VERSION or newer. Use Ubuntu 26.04 or newer. If you install libvirt yourself, add --no-deps"
}

# A version without a build for this host, such as a main build that was
# cancelled, is only found out by asking for its file.
check_agent_download() {
  [ -z "$STRATO_AGENT_BIN" ] || return 0
  command -v curl >/dev/null 2>&1 || die "curl is required to download the agent"
  curl -fsSL "$(release_url)/${ASSET}.sha256" -o /dev/null \
    || die "no strato-agent to download for ${OS}/${ARCH} at version '${VERSION}' ($(release_url)/${ASSET}). Name another release with --version, or build the agent and pass --strato-agent-bin"
}

[ -n "$ENROLLMENT_TOKEN" ] || [ -z "$ENROLLMENT_API_URL" ] \
  || die "--enrollment-api-url requires --enrollment-token"

if [ -z "$RENEW_IDENTITY" ] && [ "$UPGRADE_SPIRE_AGENT" -eq 0 ]; then
  # Values given by hand can be checked now. The ones a token stands for are
  # checked once it has been exchanged for them.
  [ -n "$ENROLLMENT_TOKEN" ] || check_bootstrap_values
  check_flag_files
  check_host_packages
  check_agent_download
fi

if [ -n "$ENROLLMENT_TOKEN" ]; then
  redeem_enrollment
  check_bootstrap_values
fi

# The first run's trust bundle is for the first run's trust domain. In another
# one, spire-agent would trust nobody.
drop_outdated_trust_bundle() {
  local domain
  [ "$EARLIER_TRUST_BUNDLE" -eq 1 ] || return 0
  domain="$(sed -n 's/^[[:space:]]*trust_domain[[:space:]]*=[[:space:]]*"\(.*\)".*/\1/p' \
    "$SPIRE_CONF_DIR/agent.conf" 2>/dev/null | head -1)"
  [ -n "$domain" ] && [ "$domain" != "$TRUST_DOMAIN" ] || return 0
  warn "this host moves from trust domain $domain to $TRUST_DOMAIN, so its earlier --trust-bundle no longer fits; add --trust-bundle with one for $TRUST_DOMAIN"
  TRUST_BUNDLE=""
}
[ "$UPGRADE_SPIRE_AGENT" -eq 1 ] || drop_outdated_trust_bundle

# --- credential renewal ------------------------------------------------------

# A spire-agent that has already attested keeps its SVID and private key in
# data_dir and ignores the join token from then on. That is right for an
# ordinary re-run (upgrading binaries must not force re-attestation), and wrong
# for a re-enrollment: the operator has revoked the old grant and been handed a
# fresh bootstrap command, so the stored identity is dead. Re-enrollment can also
# move the node into a *different* trust domain, where the old SVID is not merely
# revoked but meaningless.
#
# Distinguish the two by what the new bootstrap command carries: a changed trust
# domain, or a join token this node has not already redeemed. A plain re-run
# replays the same command, so both compare equal and the data dir survives.
reset_spire_data_dir_if_reenrolling() {
  local conf="$SPIRE_CONF_DIR/agent.conf"
  [ -f "$conf" ] || return 0
  [ -d "$SPIRE_DATA_DIR" ] || return 0

  local prev_td prev_token reason=""
  prev_td="$(sed -n 's/^[[:space:]]*trust_domain[[:space:]]*=[[:space:]]*"\(.*\)".*/\1/p' "$conf" | head -1)"
  prev_token="$(sed -n 's/^[[:space:]]*join_token[[:space:]]*=[[:space:]]*"\(.*\)".*/\1/p' "$conf" | head -1)"

  if [ -n "$prev_td" ] && [ "$prev_td" != "$TRUST_DOMAIN" ]; then
    reason="trust domain changed ($prev_td -> $TRUST_DOMAIN)"
  elif [ -n "$prev_token" ] && [ "$prev_token" != "$JOIN_TOKEN" ]; then
    reason="a new join token was issued (re-enrollment)"
  fi

  [ -n "$reason" ] || return 0

  log "Resetting $SPIRE_DATA_DIR: $reason"
  # Stop first: a running spire-agent would keep serving the old SVID from
  # memory and rewrite its key material on shutdown.
  if [ "$USE_SYSTEMD" -eq 1 ] && command -v systemctl >/dev/null 2>&1; then
    systemctl stop spire-agent.service 2>/dev/null || true
  else
    pkill -f "spire-agent run" 2>/dev/null || true
  fi
  # Contents, not the directory: it may be a mount point, and the KeyManager
  # "disk" plugin is configured to write into this exact path. `find -delete`
  # rather than a glob so dotfiles go too and an empty directory is not an
  # error.
  find "${SPIRE_DATA_DIR:?}" -mindepth 1 -delete \
    || die "could not clear $SPIRE_DATA_DIR; remove it by hand and re-run"
}

# The new join token, and the replacement trust bundle when one was given. All
# other settings in the file are the operator's.
write_renewed_spire_conf() {
  local conf="$SPIRE_CONF_DIR/agent.conf" bundle_path="" updated
  if [ -n "$TRUST_BUNDLE" ]; then
    bundle_path="$SPIRE_CONF_DIR/bundle.pem"
    [ "$TRUST_BUNDLE" -ef "$bundle_path" ] || cp "$TRUST_BUNDLE" "$bundle_path"
  fi
  updated="$(NEW_TOKEN="$JOIN_TOKEN" NEW_BUNDLE="$bundle_path" awk '
    /^[[:space:]]*join_token[[:space:]]*=/ {
      print "    join_token = \"" ENVIRON["NEW_TOKEN"] "\""; found = 1; next
    }
    ENVIRON["NEW_BUNDLE"] != "" && /^[[:space:]]*(insecure_bootstrap|trust_bundle_path)[[:space:]]*=/ {
      print "    trust_bundle_path = \"" ENVIRON["NEW_BUNDLE"] "\""; next
    }
    { print }
    END { exit !found }
  ' "$conf")" || die "$conf has no join_token setting; it was not written by this installer"
  # In place, so the file keeps its owner and 0600 mode.
  printf '%s\n' "$updated" > "$conf"
}

renew_credentials() {
  # The preflight matched this host to the command. The token has to match too.
  [ "spiffe://$TRUST_DOMAIN/agent/$AGENT_NAME" = "$RENEW_IDENTITY" ] \
    || die "the token is for spiffe://$TRUST_DOMAIN/agent/$AGENT_NAME, not $RENEW_IDENTITY; renew the agent again and run the command unchanged"

  # The command doesn't say how this node was installed. Without our units,
  # another supervisor runs these.
  if [ ! -f "$SPIRE_UNIT_FILE" ] || ! command -v systemctl >/dev/null 2>&1; then
    USE_SYSTEMD=0
  fi

  reset_spire_data_dir_if_reenrolling
  write_renewed_spire_conf

  if [ "$USE_SYSTEMD" -eq 0 ]; then
    log "Credentials renewed. Restart spire-agent, then strato-agent."
    return 0
  fi

  # A crashed spire-agent can leave its socket behind, which would end the
  # wait below before the new one has attested.
  systemctl stop spire-agent.service 2>/dev/null || true
  rm -f "$SPIRE_SOCKET"
  log "Starting spire-agent"
  systemctl reset-failed spire-agent.service 2>/dev/null || true
  systemctl start spire-agent.service
  for _ in $(seq 1 30); do
    [ -S "$SPIRE_SOCKET" ] && break
    sleep 1
  done
  [ -S "$SPIRE_SOCKET" ] \
    || die "spire-agent did not attest within 30s; see: journalctl -u spire-agent. If it does not trust the SPIRE server's certificate, renew again and add --trust-bundle with a current bundle"
  if [ ! -f "$UNIT_FILE" ]; then
    log "Credentials renewed. Restart strato-agent."
    return 0
  fi
  log "Restarting strato-agent"
  systemctl reset-failed strato-agent.service 2>/dev/null || true
  systemctl restart strato-agent.service
  log "Done. Follow along with: journalctl -fu strato-agent"
}

if [ -n "$RENEW_IDENTITY" ]; then
  renew_credentials
  exit 0
fi

# --- spire-agent download and upgrade ------------------------------------------

# fetch <url> <dest> <what>
fetch() {
  curl -fsSL "$1" -o "$2" || die "download failed: $1 ($3)"
}

# Leaves the verified binary of the pinned version at <directory>/spire-agent.
download_spire_agent() { # <directory>
  local name="spire-${SPIRE_VERSION}-linux-${GOARCH}-musl"
  local base="https://github.com/spiffe/spire/releases/download/v${SPIRE_VERSION}"
  log "Downloading spire-agent ${SPIRE_VERSION} (${GOARCH})"
  fetch "${base}/${name}.tar.gz" "$1/${name}.tar.gz" "spire-agent"
  fetch "${base}/${name}_sha256sum.txt" "$1/sums.txt" "spire checksum"
  (cd "$1" && sha256sum -c sums.txt >/dev/null) || die "checksum verification failed for ${name}.tar.gz"
  tar -xzf "$1/${name}.tar.gz" -C "$1" --strip-components=2 "spire-${SPIRE_VERSION}/bin/spire-agent" \
    || die "SPIRE tarball did not contain bin/spire-agent"
}

# Restarts spire-agent alone and waits until it serves certificates again.
# strato-agent requires spire-agent.service, so an ordinary restart would restart
# it too. It has no need for that: it keeps its certificate and its connection,
# and picks up the new spire-agent within seconds.
restart_spire_agent() { # <binary>
  systemctl reset-failed spire-agent.service 2>/dev/null || true
  systemctl --job-mode=ignore-dependencies restart spire-agent.service || return 1
  for _ in $(seq 1 30); do
    "$1" healthcheck -socketPath "$SPIRE_SOCKET" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}

# The version that runs now. An interrupted upgrade leaves the old process running
# after its binary was replaced; Linux still executes the old one through /proc.
running_spire_agent_version() {
  local pid
  pid="$(systemctl show --property MainPID --value spire-agent.service 2>/dev/null)" || return 0
  [ "${pid:-0}" -gt 0 ] || return 0
  "/proc/$pid/exe" --version 2>&1 || true
}

upgrade_spire_agent() {
  local conf="$SPIRE_CONF_DIR/agent.conf" binary="" current running tmp
  if [ -f "$SPIRE_UNIT_FILE" ] && [ -f "$conf" ] && command -v systemctl >/dev/null 2>&1; then
    binary="$(sed -n 's/^ExecStart=\([^ ]*\) .*/\1/p' "$SPIRE_UNIT_FILE" | head -1)"
  fi
  [ -n "$binary" ] && [ -x "$binary" ] \
    || die "no spire-agent from this installer runs here ($SPIRE_UNIT_FILE and $conf are expected). Replace its binary yourself"

  current="$("$binary" --version 2>&1)"
  running="$(running_spire_agent_version)"
  if [ "$current" = "$SPIRE_VERSION" ] && [ "${running:-$current}" = "$SPIRE_VERSION" ]; then
    log "spire-agent $SPIRE_VERSION is already installed"
    return 0
  fi
  # A node whose certificate has expired can't attest again after a restart, and
  # that must not look like a failed upgrade.
  "$binary" healthcheck -socketPath "$SPIRE_SOCKET" >/dev/null 2>&1 \
    || die "spire-agent is not healthy; fix that first (journalctl -u spire-agent). A node that was offline for too long needs its credentials renewed"

  if [ "$current" = "$SPIRE_VERSION" ]; then
    # An earlier run stopped between replacing the binary and the restart.
    log "spire-agent $SPIRE_VERSION is installed, but $running still runs; restarting it"
    current="$running"
  else
    tmp="$(mktemp -d)"
    # shellcheck disable=SC2064
    trap "rm -rf '$tmp'" RETURN
    download_spire_agent "$tmp"
    "$tmp/spire-agent" validate -config "$conf" \
      || die "spire-agent $SPIRE_VERSION does not accept $conf (see above); nothing was changed"

    log "Upgrading spire-agent $current to $SPIRE_VERSION"
    cp -p "$binary" "$binary.prev"
    # Staged beside the binary, so that the rename is atomic.
    install -m 0755 "$tmp/spire-agent" "$binary.new"
    mv -f "$binary.new" "$binary"
  fi
  if ! restart_spire_agent "$binary"; then
    warn "spire-agent $SPIRE_VERSION did not become healthy; going back to $current"
    mv -f "$binary.prev" "$binary"
    restart_spire_agent "$binary" || warn "spire-agent $current is not healthy either"
    die "spire-agent was not upgraded; see: journalctl -u spire-agent"
  fi
  log "Done. The previous version is at $binary.prev"
}

if [ "$UPGRADE_SPIRE_AGENT" -eq 1 ]; then
  upgrade_spire_agent
  if [ -f "$HOST_SETUP_FILE" ]; then save_choices; fi
  exit 0
fi

# --- binary install ----------------------------------------------------------

sha256_verify() {
  # $1: directory holding both the asset and <asset>.sha256
  if command -v sha256sum >/dev/null 2>&1; then
    (cd "$1" && sha256sum -c "${ASSET}.sha256")
  elif command -v shasum >/dev/null 2>&1; then
    (cd "$1" && shasum -a 256 -c "${ASSET}.sha256")
  else
    die "sha256sum or shasum is required to verify the agent"
  fi
}

install_binary() {
  if [ -n "$STRATO_AGENT_BIN" ]; then
    log "Using existing binary at $STRATO_AGENT_BIN"
    return 0
  fi

  command -v curl >/dev/null 2>&1 || die "curl is required to download the binary"
  command -v tar  >/dev/null 2>&1 || die "tar is required to unpack the binary"

  local base; base="$(release_url)"

  local tmp
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN

  log "Downloading ${ASSET} (${VERSION})"
  curl -fsSL "${base}/${ASSET}" -o "${tmp}/${ASSET}" || die \
    "download failed: ${base}/${ASSET} — no published binary for ${OS}/${ARCH} at '${VERSION}'? Build from source or use the Docker image (ghcr.io/${REPO}-agent)."

  if curl -fsSL "${base}/${ASSET}.sha256" -o "${tmp}/${ASSET}.sha256" 2>/dev/null; then
    log "Verifying checksum"
    sha256_verify "$tmp" || die "checksum verification failed for ${ASSET}"
  else
    die "missing checksum for ${ASSET}; refusing an unverified agent"
  fi

  tar -xzf "${tmp}/${ASSET}" -C "$tmp" strato-agent \
    || die "release tarball did not contain a 'strato-agent' binary"

  chmod 0755 "${tmp}/strato-agent"
  "${tmp}/strato-agent" --version || die "downloaded agent cannot execute on this host"
  install -d "$BIN_DIR"
  install -m 0755 "${tmp}/strato-agent" "${BIN_DIR}/strato-agent"
  STRATO_AGENT_BIN="${BIN_DIR}/strato-agent"
  log "Installed strato-agent to ${STRATO_AGENT_BIN}"
  "$STRATO_AGENT_BIN" --version 2>/dev/null | head -n1 || true
}

# Before the first change, so that a run that fails doesn't forget them either.
save_choices

if [ -n "$HOST_MEMORY_PROFILE" ]; then
  python3 "$HOST_MEMORY_TOOL" install --config "$HOST_MEMORY_PROFILE"
fi

install_binary

# --- sandbox guest base image (optional, Linux only) -------------------------
# The kernel + init/guest-agent (issue #419) a host needs to boot sandboxes.
# Off by default: without it the agent simply never advertises the
# sandbox_runtime capability (SandboxRuntimeProbe), so the control plane won't
# place sandboxes here. The tarball is the on-disk layout the agent expects at
# sandbox_guest_image_path (default /var/lib/strato/sandbox/guest).
SANDBOX_GUEST_DIR="${STRATO_STATE_DIR}/sandbox/guest"

install_sandbox_guest() {
  if [ "$OS" != "linux" ]; then
    warn "sandboxes are Linux/Firecracker only; skipping --sandbox-guest on ${OS}"
    return 0
  fi
  command -v curl >/dev/null 2>&1 || die "curl is required to download the sandbox guest image"
  # The guest artifacts use the toolchain arch name (aarch64), not uname's arm64.
  local garch; garch=$([ "$ARCH" = "arm64" ] && echo aarch64 || echo "$ARCH")
  local asset="sandbox-guest-${garch}.tar.gz"

  local base; base="$(release_url)"

  local tmp; tmp="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  log "Downloading sandbox guest image (${asset})"
  curl -fSL "${base}/${asset}" -o "${tmp}/${asset}" \
    || die "download failed: ${base}/${asset} — no published sandbox guest image for ${garch}? Build it with sandbox-guest/build.sh."
  if curl -fsSL "${base}/${asset}.sha256" -o "${tmp}/${asset}.sha256" 2>/dev/null; then
    (cd "$tmp" && sha256sum -c "${asset}.sha256") || die "checksum verification failed for ${asset}"
  else
    die "missing checksum for ${asset}; refusing an unverified sandbox guest image"
  fi

  install -d "$SANDBOX_GUEST_DIR"
  # Root's tar would give the files to whoever built the release.
  tar --no-same-owner -xzf "${tmp}/${asset}" -C "$SANDBOX_GUEST_DIR" \
    || die "failed to extract ${asset} into ${SANDBOX_GUEST_DIR}"
  log "Installed sandbox guest image to ${SANDBOX_GUEST_DIR}"
}

if [ "$INSTALL_SANDBOX_GUEST" -eq 1 ]; then
  install_sandbox_guest
fi

# --- SPIRE / telemetry binaries ------------------------------------------------
# Official GitHub release artifacts, pinned versions. Each install is skipped
# when a binary of the requested version is already where the unit runs it from.
# One elsewhere on PATH doesn't count: the unit wouldn't find it.

install_spire_agent() {
  if [ -x "${BIN_DIR}/spire-agent" ] \
    && [ "$("${BIN_DIR}/spire-agent" --version 2>&1)" = "$SPIRE_VERSION" ]; then
    log "spire-agent $SPIRE_VERSION already installed; skipping download"
    return 0
  fi
  local tmp
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  download_spire_agent "$tmp"
  install -m 0755 "${tmp}/spire-agent" "${BIN_DIR}/spire-agent"
  log "Installed spire-agent to ${BIN_DIR}/spire-agent"
}

install_alloy() {
  if [ -x "$ALLOY_BIN" ] && "$ALLOY_BIN" --version 2>&1 | grep -qwF "${ALLOY_VERSION}"; then
    log "alloy ${ALLOY_VERSION} already installed; skipping download"
    return 0
  fi
  command -v unzip >/dev/null 2>&1 \
    || die "unzip is required to install Alloy (apt-get install unzip, or pass --no-telemetry)"
  local zip="alloy-linux-${GOARCH}.zip"
  local base="https://github.com/grafana/alloy/releases/download/${ALLOY_VERSION}"
  local tmp
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  log "Downloading Grafana Alloy ${ALLOY_VERSION} (${GOARCH})"
  fetch "${base}/${zip}" "${tmp}/${zip}" "alloy"
  fetch "${base}/SHA256SUMS" "${tmp}/SHA256SUMS" "alloy checksums"
  (cd "$tmp" && grep " ${zip}\$" SHA256SUMS | sha256sum -c - >/dev/null) \
    || die "checksum verification failed for ${zip}"
  unzip -o -q "${tmp}/${zip}" -d "$tmp"
  install -d "$(dirname "$ALLOY_BIN")"
  install -m 0755 "${tmp}/alloy-linux-${GOARCH}" "$ALLOY_BIN"
  log "Installed alloy to $ALLOY_BIN"
}

install_spiffe_helper() {
  if [ -x "${BIN_DIR}/spiffe-helper" ] \
    && "${BIN_DIR}/spiffe-helper" -version 2>&1 | grep -qF "${SPIFFE_HELPER_VERSION#v}"; then
    log "spiffe-helper ${SPIFFE_HELPER_VERSION} already installed; skipping download"
    return 0
  fi
  # spiffe-helper release assets use uname-style arch (x86_64/arm64) — matches
  # $ARCH, not $GOARCH. No checksum file is published for it, so the checksums
  # of the pinned version are kept here (downloaded and hashed 2026-12-28).
  local tarball="spiffe-helper_${SPIFFE_HELPER_VERSION}_Linux-${ARCH}.tar.gz"
  local base="https://github.com/spiffe/spiffe-helper/releases/download/${SPIFFE_HELPER_VERSION}"
  local tmp
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  log "Downloading spiffe-helper ${SPIFFE_HELPER_VERSION} (${ARCH})"
  fetch "${base}/${tarball}" "${tmp}/${tarball}" "spiffe-helper"
  local expected=""
  case "${SPIFFE_HELPER_VERSION}/${ARCH}" in
    v0.11.0/x86_64) expected=7fba909574320d6a656e2e7d7f0657890fefad08a2abecd86c7bafe62d6d9134 ;;
    v0.11.0/arm64)  expected=0386fd6113c4a4fcdd13cbf1663cdc29441d65f25c12a3662c6c9b01505bf329 ;;
  esac
  if [ -n "$expected" ]; then
    (cd "$tmp" && echo "$expected  $tarball" | sha256sum -c - >/dev/null) \
      || die "checksum verification failed for ${tarball}"
  else
    warn "this installer has no checksum for spiffe-helper ${SPIFFE_HELPER_VERSION}, which --spiffe-helper-version chose; installing it unverified"
  fi
  tar -xzf "${tmp}/${tarball}" -C "$tmp" spiffe-helper \
    || die "spiffe-helper tarball did not contain a 'spiffe-helper' binary"
  install -m 0755 "${tmp}/spiffe-helper" "${BIN_DIR}/spiffe-helper"
  log "Installed spiffe-helper to ${BIN_DIR}/spiffe-helper"
}

install_tayga() {
  [ "$NETWORK_MODE" = "ovn" ] || return 0
  local asset="tayga-${TAYGA_VERSION}-linux-${GOARCH}"
  local expected
  case "$GOARCH" in
    amd64) expected=9508582a58b4682e7294aec2cfa1e2640fe8438fe9462ad19dcc9d76799d0165 ;;
    arm64) expected=f613c3b61ba663da8d0865da6085b295a4d981e6ee3126a6fa6b73430938ca14 ;;
    *) die "No pinned Tayga for $GOARCH" ;;
  esac
  if [ -x "$BIN_DIR/tayga" ] && echo "$expected  $BIN_DIR/tayga" | sha256sum -c - >/dev/null 2>&1; then
    return 0
  fi
  local tmp
  tmp=$(mktemp -d)
  fetch "https://github.com/apalrd/tayga/releases/download/$TAYGA_VERSION/$asset" "$tmp/$asset" "tayga"
  echo "$expected  $tmp/$asset" | sha256sum -c - >/dev/null || die "checksum verification failed for $asset"
  install -m 0755 "$tmp/$asset" "$BIN_DIR/tayga"
  rm -rf "$tmp"
}

# Each version has its own folder and the earlier ones stay, because a snapshot
# of a sandbox loads only in a Firecracker with the same state format. The agent
# finds them there by itself.
FIRECRACKER_DIR="/usr/local/lib/strato/firecracker"
# Where the agent looks for a host's own Firecracker first.
HOST_FIRECRACKERS="/usr/local/bin/firecracker /usr/bin/firecracker"

install_firecracker() {
  [ "$OS" = "linux" ] || return 0
  if grep -qsE '^[[:space:]]*firecracker_binary_path[[:space:]]*=' "${STRATO_CONF_DIR}/config.toml"; then
    log "Leaving Firecracker to firecracker_binary_path in ${STRATO_CONF_DIR}/config.toml"
    return 0
  fi
  local own
  for own in $HOST_FIRECRACKERS; do
    if [ -x "$own" ]; then
      log "Using this host's own Firecracker, ${own}, for sandboxes"
      return 0
    fi
  done
  local dir="${FIRECRACKER_DIR}/${FIRECRACKER_VERSION}"
  if "${dir}/firecracker" --version 2>/dev/null | grep -qwF "v${FIRECRACKER_VERSION}" \
    && "${dir}/jailer" --version 2>/dev/null | grep -qwF "v${FIRECRACKER_VERSION}"; then
    log "Firecracker ${FIRECRACKER_VERSION} already installed; skipping download"
    return 0
  fi
  local expected garch
  case "$GOARCH" in
    amd64) garch=x86_64  expected=400ed33374acad0ab938d0462bfcc4b86a972ea0ae36c8caaab2cf9dc9df5d4a ;;
    arm64) garch=aarch64 expected=73ff6d342a3a318c8c233325dbcbc422ee40713ea174d53c190bf76cd2f6d19d ;;
    *) die "No pinned Firecracker for $GOARCH" ;;
  esac
  local release="v${FIRECRACKER_VERSION}-${garch}"
  local tarball="firecracker-${release}.tgz"
  local tmp
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  log "Downloading Firecracker ${FIRECRACKER_VERSION} (${garch})"
  fetch "https://github.com/firecracker-microvm/firecracker/releases/download/v${FIRECRACKER_VERSION}/${tarball}" \
    "${tmp}/${tarball}" "firecracker"
  (cd "$tmp" && echo "$expected  $tarball" | sha256sum -c - >/dev/null) \
    || die "checksum verification failed for ${tarball}"
  tar -xzf "${tmp}/${tarball}" -C "$tmp" "release-${release}/firecracker-${release}" "release-${release}/jailer-${release}" \
    || die "the Firecracker tarball did not contain 'firecracker' and 'jailer'"
  install -d "$dir"
  # The agent looks for firecracker, so it goes last.
  install -m 0755 "${tmp}/release-${release}/jailer-${release}" "${dir}/jailer"
  install -m 0755 "${tmp}/release-${release}/firecracker-${release}" "${dir}/firecracker"
  log "Installed Firecracker to ${dir}"
}

install_coredns() {
  # The per-network DNS resolver (STR-40). Not packaged by Debian/Ubuntu in a
  # version worth pinning to, and the agent invokes it by absolute path, so it
  # is downloaded like spire-agent and alloy rather than apt-installed.
  #
  # Only relevant in OVN mode: the resolver terminates on a per-network OVN
  # localport, which does not exist under user-mode networking. One process
  # serves every network on the host, in the host namespace (ADR 0008).
  if [ "$NETWORK_MODE" != "ovn" ]; then
    return 0
  fi
  # Probed at the path the *agent* looks in, not through PATH. The agent
  # resolves CoreDNS from an absolute candidate list, so a binary on PATH but
  # outside that list (say /usr/sbin/coredns) would make this skip the install
  # and then leave the agent registering `resolverCapable: false` — which, per
  # the site-wide fold, withholds the resolver from every network in the site.
  if [ -x "${BIN_DIR}/coredns" ] \
    && "${BIN_DIR}/coredns" -version 2>&1 | grep -q "CoreDNS-${COREDNS_VERSION}"; then
    log "coredns ${COREDNS_VERSION} already installed; skipping download"
    return 0
  fi
  local tarball="coredns_${COREDNS_VERSION}_linux_${GOARCH}.tgz"
  local base="https://github.com/coredns/coredns/releases/download/v${COREDNS_VERSION}"
  local tmp
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  log "Downloading CoreDNS ${COREDNS_VERSION} (${GOARCH})"
  fetch "${base}/${tarball}" "${tmp}/${tarball}" "coredns"
  # Verified like every other artifact here. CoreDNS publishes a per-asset
  # sha256 beside the tarball. What lands is a root-owned binary the agent execs
  # inside every tenant network namespace to parse packets a guest chose, which
  # makes it the last thing on this host that should arrive unverified.
  fetch "${base}/${tarball}.sha256" "${tmp}/${tarball}.sha256" "coredns checksum"
  (cd "$tmp" && sha256sum -c "${tarball}.sha256" >/dev/null) \
    || die "checksum verification failed for ${tarball}"
  tar -xzf "${tmp}/${tarball}" -C "$tmp" coredns \
    || die "coredns tarball did not contain a 'coredns' binary"
  install -m 0755 "${tmp}/coredns" "${BIN_DIR}/coredns"
  log "Installed coredns to ${BIN_DIR}/coredns"
}

# (Invoked after install_deps below: install_alloy needs the unzip package.)

# --- host dependencies -------------------------------------------------------
# Mirrors the runtime packages in agent/Dockerfile. Hypervisor hosts run only
# the OVN/OVS chassis side; the NB/SB/northd central is a separate deployment.

apt_packages() {
  local qemu_system firmware
  if [ "$ARCH" = "arm64" ]; then
    qemu_system="qemu-system-arm"
    firmware="qemu-efi-aarch64"
  else
    qemu_system="qemu-system-x86"
    firmware="ovmf"
  fi
  # Base: local disk tooling (qemu-img), genisoimage for the cloud-init seed ISO
  # every bootstrapped VM gets, the Ceph RBD client used by external pool
  # backends, the qemu-system for this arch, UEFI firmware for disk-image boot,
  # glib (QEMUKit links it), and socat. ceph-common installs both `rbd`
  # and the krbd userspace map/unmap frontend; it does not install or start a
  # monitor, manager, or OSD.
  local pkgs=(qemu-utils genisoimage ceph-common "$qemu_system" "$firmware" libglib2.0-0 socat ca-certificates)
  # libvirtd is the second daemon the agent drives VMs through: the daemon
  # itself plus virsh, which both this script's preflight and the agent's use
  # to prove qemu:///system is reachable and new enough. swtpm backs guest
  # TPM 2.0 devices — libvirt starts and supervises it per domain, so it must
  # be on the host even though the agent never launches it itself.
  pkgs+=(libvirt-daemon-system libvirt-clients swtpm swtpm-tools)
  if [ "$NETWORK_MODE" = "ovn" ]; then
    # procps supplies `sysctl`, which the per-network resolver foot uses for
    # isolation settings. iproute2's `ip` has no `sysctl` subcommand. nftables
    # supplies `nft`, for the firewall at a routed site.
    pkgs+=(ovn-host ovn-common openvswitch-switch openvswitch-common procps nftables iputils-ping)
    # FRR peers with the upstream routers at a BGP site. frr-pythontools has the
    # script that changes its config without dropping sessions.
    pkgs+=(frr frr-pythontools)
  fi
  if [ "$CEPH_CLUSTER" -eq 1 ]; then
    # cephadm runs Ceph's daemons in containers and reaches the site's other
    # hosts as root over SSH. Monitors stop working when their clocks differ.
    pkgs+=(cephadm podman lvm2 chrony openssh-server)
  fi
  if [ "$INSTALL_TELEMETRY" -eq 1 ]; then
    # Grafana Alloy releases ship as zip archives.
    pkgs+=(unzip)
  fi
  printf '%s\n' "${pkgs[@]}"
}

install_deps() {
  [ "$INSTALL_DEPS" -eq 1 ] || { log "Skipping package install (--no-deps)"; return 0; }
  local pkgs
  mapfile -t pkgs < <(apt_packages | grep -vx cephadm)
  log "Installing host packages: ${pkgs[*]}"
  DEBIAN_FRONTEND=noninteractive apt-get -q install -y "${pkgs[@]}"
  if [ "$CEPH_CLUSTER" -eq 1 ]; then
    # On its own, because it recommends Docker. That would come on top of Podman,
    # and it stops the host from forwarding packets.
    DEBIAN_FRONTEND=noninteractive apt-get -q install -y --no-install-recommends cephadm
  fi
}

# Ubuntu restarts services by itself in two ways, and either one can hit a host
# with running VMs:
#
# - needrestart, after any package update, restarts every service that still uses
#   the old copy of a library. Ubuntu's own list spares libvirt and FRR, but not
#   the services below. Restarting Open vSwitch cuts the network of every VM for
#   as long as it takes, and stopping strato-agent also stops DNS for them.
# - unattended-upgrades installs security updates daily. The packages of Open
#   vSwitch and OVN restart their services when they are updated. FRR's doesn't,
#   but its new config tool would then talk to the old daemons.
#
# This also holds back the security updates of those three packages, until
# someone installs them (docs/deployment/agents.md, "Updating host packages").
protect_host_services() {
  command -v apt-get >/dev/null 2>&1 || return 0
  log "Keeping automatic updates from restarting the agent and the VMs' network"
  mkdir -p "$NEEDRESTART_CONF_DIR"
  cat > "$NEEDRESTART_CONF_DIR/50-strato.conf" << 'EOF'
# Written by Strato's install.sh, which replaces this file when it runs again.
# needrestart still lists these services, but no longer restarts them by itself.
$nrconf{override_rc}{qr(^strato-)} = 0;
$nrconf{override_rc}{qr(^spire-agent)} = 0;
$nrconf{override_rc}{qr(^(openvswitch|ovs|ovn))} = 0;
EOF
  # With --no-deps, which updates to install is the operator's decision too.
  [ "$INSTALL_DEPS" -eq 1 ] && [ "$NETWORK_MODE" = "ovn" ] || return 0
  mkdir -p "$APT_CONF_DIR"
  cat > "$APT_CONF_DIR/52strato-unattended-upgrades" << 'EOF'
// Written by Strato's install.sh, which replaces this file when it runs again.
// Updating these can interrupt the network of running VMs, so they wait for
// someone to install them: see "Updating host packages" in
// docs/deployment/agents.md. Each line matches the start of a package's name.
Unattended-Upgrade::Package-Blacklist {
  "openvswitch-";
  "ovn-";
  "frr";
};
EOF
}

# Before the packages: installing them can already start needrestart.
protect_host_services
install_deps

# --- libvirt configuration ---------------------------------------------------
# The agent drives VMs through libvirtd at qemu:///system, and the architecture
# invariant is that the *agent* owns every path under /var/lib/strato. libvirt's
# qemu driver disagrees by default: it runs QEMU as libvirt-qemu:kvm and chowns
# each domain's disks to that uid on start.
#
# The fix is not to switch labeling off. `security_driver = "none"`,
# `dynamic_ownership = 0` and `<seclabel type='none'/>` are global off-switches
# that also stop libvirt preparing its *own* runtime artifacts — the swtpm
# control socket under /run/libvirt — for the QEMU uid, which fails the domain
# start outright (validated in issue #899). Instead leave the DAC driver running
# and point it at the agent's own account: relabeling is then a no-op on files
# the agent already owns, and libvirt still manages swtpm and NVRAM correctly.
#
# AppArmor stays enabled for the same reason it does everywhere else — a denial
# is a profile to fix, not a driver to disable.

LIBVIRT_SOCKET_UNIT=""
LIBVIRT_SERVICE_UNIT=""

# Modular libvirt (virtqemud) vs monolithic (libvirtd): which one answers
# qemu:///system varies by distro release, and both sets of units can be
# installed at once. An enabled unit is the authoritative answer; failing that
# prefer the modular daemon, which is what upstream ships going forward.
detect_libvirt_units() {
  command -v systemctl >/dev/null 2>&1 || return 0
  local unit
  for unit in virtqemud.socket libvirtd.socket; do
    if systemctl is-enabled "$unit" >/dev/null 2>&1; then
      LIBVIRT_SOCKET_UNIT="$unit"
      LIBVIRT_SERVICE_UNIT="${unit%.socket}.service"
      return 0
    fi
  done
  for unit in virtqemud.socket libvirtd.socket; do
    if systemctl cat "$unit" >/dev/null 2>&1; then
      LIBVIRT_SOCKET_UNIT="$unit"
      LIBVIRT_SERVICE_UNIT="${unit%.socket}.service"
      return 0
    fi
  done
}

# set_qemu_conf_key <key> <literal value> — rewrite or append one qemu.conf
# assignment, touching nothing else. Returns 0 if the file changed, 1 if the key
# already held this value (so callers can skip the daemon restart).
#
# Only uncommented assignments are matched: libvirt ships the whole file as
# commented-out keys documenting their defaults, and those lines are reference
# material an operator reads — they must survive re-runs untouched.
#
# Duplicate assignments are collapsed to one, and the *last* occurrence decides
# whether the file already agrees with us. libvirt's parser lets the last
# assignment win, so a file carrying two `user =` lines would otherwise be read
# as already-correct from the first while libvirt ran with the second — a silent
# no-op in exactly the hand-edited case this function exists to fix. Collapsing
# rather than rewriting each in place is what makes a second run a no-op.
#
# awk with the value passed through ENVIRON rather than sed, for the same reason
# set_spiffe_key does it below: the value is data, never a replacement pattern.
set_qemu_conf_key() {
  local key="$1" value="$2"
  if grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$LIBVIRT_QEMU_CONF"; then
    local current occurrences
    current="$(sed -n \
      "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\(.*[^[:space:]]\)[[:space:]]*\$/\1/p" \
      "$LIBVIRT_QEMU_CONF" | tail -1)"
    occurrences="$(grep -cE "^[[:space:]]*${key}[[:space:]]*=" "$LIBVIRT_QEMU_CONF")"
    # Already right *and* stated once: nothing to do. Collapsing duplicates is
    # worth a rewrite even when the effective value matches.
    if [ "$current" = "$value" ] && [ "$occurrences" -eq 1 ]; then
      return 1
    fi
    log "Setting ${key} = ${value} in $LIBVIRT_QEMU_CONF (was ${current})"
    # cp -p first so the redirect below truncates a file that already carries the
    # original's mode and ownership: qemu.conf is 0600 root on Debian/Ubuntu and
    # can hold VNC/SPICE passwords and TLS material, and a bare `> tmp` would
    # create it 0644 under the ambient umask — both exposing it in /etc/libvirt
    # while it exists and widening the real file once moved into place.
    cp -p "$LIBVIRT_QEMU_CONF" "$LIBVIRT_QEMU_CONF.tmp"
    # Our assignment lands at the first match's position; any further ones are
    # dropped, leaving exactly one so the next run sees nothing to do.
    QEMU_CONF_KEY="$key" QEMU_CONF_VALUE="$value" awk '
      BEGIN { key = ENVIRON["QEMU_CONF_KEY"]; value = ENVIRON["QEMU_CONF_VALUE"] }
      $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
        if (!written) { print key " = " value; written = 1 }
        next
      }
      { print }
    ' "$LIBVIRT_QEMU_CONF" > "$LIBVIRT_QEMU_CONF.tmp" \
      && mv "$LIBVIRT_QEMU_CONF.tmp" "$LIBVIRT_QEMU_CONF"
    return 0
  fi
  if ! grep -q '^# --- strato-agent (managed' "$LIBVIRT_QEMU_CONF"; then
    cat >> "$LIBVIRT_QEMU_CONF" << 'EOF'

# --- strato-agent (managed by deploy/agent/install.sh) -----------------------
# Run QEMU as the account strato-agent runs as, so libvirt's dynamic ownership
# is a no-op on the VM tree the agent owns (/var/lib/strato/vms/<uuid>/) while
# libvirt keeps preparing its own swtpm/NVRAM artifacts for that same uid.
# dynamic_ownership stays 1 (the default): switching it off breaks the latter.
# Do not add security_driver = "none" — AppArmor is expected to stay enabled.
EOF
  fi
  log "Adding ${key} = ${value} to $LIBVIRT_QEMU_CONF"
  printf '%s = %s\n' "$key" "$value" >> "$LIBVIRT_QEMU_CONF"
}

# Writes the three qemu.conf keys we own. Sets LIBVIRT_CONF_CHANGED=1 when the
# file was modified, so only a real change restarts the daemon. This is the one
# piece --no-libvirt-config skips; everything else below runs regardless, because
# a host whose qemu.conf is managed elsewhere still needs its socket enabled and
# its agent account able to reach it.
LIBVIRT_CONF_CHANGED=0

configure_libvirt_conf() {
  if [ "$CONFIGURE_LIBVIRT" -eq 0 ]; then
    log "Leaving $LIBVIRT_QEMU_CONF alone (--no-libvirt-config); ensure it sets user/group = \"$AGENT_USER\" and dynamic_ownership = 1"
    return 0
  fi
  if [ ! -f "$LIBVIRT_QEMU_CONF" ]; then
    warn "$LIBVIRT_QEMU_CONF not found; is libvirt installed? Install libvirt-daemon-system and re-run, or configure it yourself (user/group = \"$AGENT_USER\")"
    return 0
  fi

  if set_qemu_conf_key user "\"$AGENT_USER\""; then LIBVIRT_CONF_CHANGED=1; fi
  if set_qemu_conf_key group "\"$AGENT_USER\""; then LIBVIRT_CONF_CHANGED=1; fi
  # Explicit rather than left to the default, so a host where someone disabled
  # it (the natural-looking fix for the ownership problem, and the wrong one)
  # is corrected on the next run.
  if set_qemu_conf_key dynamic_ownership 1; then LIBVIRT_CONF_CHANGED=1; fi

  # swtpm_user/swtpm_group are deliberately left at the distro default (tss):
  # libvirt creates the vTPM state under its own /var/lib/libvirt/swtpm, not the
  # agent-owned tree, and the spike confirmed the agent only ever needs to reach
  # the control socket. If the domain XML ends up placing TPM state under
  # /var/lib/strato (issue #902), these two keys have to follow user/group.
}

# QEMU reads the ceph.conf a Ceph volume's domain names, and libvirt's AppArmor
# profile admits only /etc/ceph/*.conf. The agent keeps one per credential in its
# own tree, so add that path to the site-local part of the profile. The keyring
# beside it stays out of reach: libvirt hands QEMU the key itself. Profiles are
# compiled when a guest starts, so nothing needs a reload.
allow_ceph_conf_in_apparmor() {
  local rule="$STRATO_STATE_DIR/ceph/*/*/ceph.conf r,"
  local file="$LIBVIRT_APPARMOR_DIR/local/abstractions/libvirt-qemu"
  [ -f "$LIBVIRT_APPARMOR_DIR/abstractions/libvirt-qemu" ] || return 0
  if [ -f "$file" ] && grep -qxF "$rule" "$file"; then return 0; fi
  if [ "$CONFIGURE_LIBVIRT" -eq 0 ]; then
    log "Leaving $file alone (--no-libvirt-config); Ceph volumes need this line in it: $rule"
    return 0
  fi
  log "Allowing QEMU to read the agent's ceph.conf files in $file"
  mkdir -p "$(dirname "$file")"
  # A last line without a newline would swallow the rule.
  if [ -s "$file" ] && [ -n "$(tail -c 1 "$file")" ]; then echo >> "$file"; fi
  printf '%s\n' "$rule" >> "$file"
}

# The agent connects to qemu:///system as itself. root needs no help; any other
# account needs the libvirt group for the socket and kvm for acceleration. Not
# governed by --no-libvirt-config: group membership is host state, not this
# file's content, and an agent that cannot open the socket never starts a VM.
grant_libvirt_access() {
  [ "$AGENT_USER" != "root" ] || return 0
  local group
  for group in libvirt kvm; do
    if getent group "$group" >/dev/null 2>&1; then
      usermod -aG "$group" "$AGENT_USER" \
        || warn "could not add $AGENT_USER to the $group group; the agent may not be able to reach qemu:///system"
    fi
  done
}

# libvirt's own `default` NAT network is not something Strato uses — the agent
# does its own IPAM and TAP management — and on a hypervisor node it is an
# unrequested virbr0, a dnsmasq bound to :53 on it, and a set of NAT rules
# sitting next to OVS. Turn off its autostart, and tear it down now when doing so
# cannot disturb a guest.
disable_libvirt_default_network() {
  command -v virsh >/dev/null 2>&1 || return 0
  # Not piped into `grep -q`: virsh writes line by line, so it dies of SIGPIPE once
  # grep has its match, and with pipefail a match then counts as none.
  local network
  network="$(LC_ALL=C virsh -c qemu:///system net-info default 2>/dev/null)" || return 0

  if grep -q '^Autostart:.*yes' <<<"$network"; then
    log "Disabling autostart of libvirt's 'default' NAT network (Strato does not use libvirt networking)"
    LC_ALL=C virsh -c qemu:///system net-autostart --disable default >/dev/null 2>&1 \
      || warn "could not disable autostart of libvirt's 'default' network; do it by hand with 'virsh net-autostart --disable default'"
  fi

  # Only destroy it when no domain is active, running or paused: on a fresh node there are none,
  # and on a host that predates this script a running guest may be using virbr0.
  # Being wrong here disconnects someone's VM, so leave it to the operator.
  local active
  active="$(LC_ALL=C virsh -c qemu:///system list --name 2>/dev/null | tr -d '[:space:]')"
  if [ -n "$active" ]; then
    warn "libvirt's 'default' network is still active and this host has active domains; leaving it up. Once they are gone: virsh net-destroy default"
    return 0
  fi
  if grep -q '^Active:.*yes' <<<"$network"; then
    log "Tearing down libvirt's 'default' NAT network (virbr0 + dnsmasq)"
    LC_ALL=C virsh -c qemu:///system net-destroy default >/dev/null 2>&1 \
      || warn "could not destroy libvirt's 'default' network; do it by hand with 'virsh net-destroy default'"
  fi
}

enable_libvirt_socket() {
  command -v systemctl >/dev/null 2>&1 || return 0
  detect_libvirt_units
  if [ -z "$LIBVIRT_SOCKET_UNIT" ]; then
    warn "no virtqemud.socket or libvirtd.socket unit found; start libvirtd yourself so qemu:///system is reachable"
    return 0
  fi
  log "Enabling $LIBVIRT_SOCKET_UNIT"
  systemctl enable --now "$LIBVIRT_SOCKET_UNIT" \
    || warn "could not enable $LIBVIRT_SOCKET_UNIT; qemu:///system may be unreachable"
  if [ "$LIBVIRT_CONF_CHANGED" -eq 1 ]; then
    # try-restart, not restart: a socket-activated daemon that hasn't been
    # triggered yet will pick the new config up when it starts, and there is no
    # reason to start it early. Restarting a running libvirtd does not disturb
    # VMs — it reconnects to the QEMU processes it left running.
    log "Restarting $LIBVIRT_SERVICE_UNIT to apply $LIBVIRT_QEMU_CONF"
    systemctl try-restart "$LIBVIRT_SERVICE_UNIT" \
      || warn "could not restart $LIBVIRT_SERVICE_UNIT; restart it by hand so the new $LIBVIRT_QEMU_CONF takes effect"
  fi
}

configure_libvirt_conf
allow_ceph_conf_in_apparmor
grant_libvirt_access
enable_libvirt_socket
disable_libvirt_default_network

install_spire_agent
install_coredns
install_tayga
# A main prerelease leaves the guest image as it is, which needs Firecracker too.
if [ "$INSTALL_SANDBOX_GUEST" -eq 1 ] || [ "$EARLIER_SANDBOX_GUEST" -eq 1 ]; then
  install_firecracker
  [ "$OS" != "linux" ] || [ -e /dev/kvm ] \
    || warn "this host has no /dev/kvm, so it can't run sandboxes: turn on virtualization in its firmware, or nested virtualization if it is a VM"
fi
if [ "$INSTALL_TELEMETRY" -eq 1 ]; then
  install_alloy
  install_spiffe_helper
fi

# --- preflight summary -------------------------------------------------------
# Fast, best-effort feedback. The agent itself runs the authoritative host
# preflight at startup and gates its reported capabilities accordingly.

PREFLIGHT_OK=1

# check_present <label> <hint> <test-command...> — reports a [ ok ]/[MISS] line.
check_present() {
  local label="$1" hint="$2"
  shift 2
  if "$@" >/dev/null 2>&1; then
    echo "    [ ok ] $label"
  else
    echo "    [MISS] $label — $hint"
    PREFLIGHT_OK=0
  fi
}

# check_kvm — /dev/kvm must exist and be read/writable for hardware accel.
check_kvm() { [ -e /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; }

# check_iso_tool — the two paths the agent runs to build a seed ISO.
check_iso_tool() { [ -x /usr/bin/genisoimage ] || [ -x /usr/bin/mkisofs ]; }

# The version qemu:///system reports, which doubles as the reachability probe:
# virsh has to connect to the daemon to answer. Empty when virsh is missing or
# the connection failed.
#
# LC_ALL=C is load-bearing: virsh prints "Running against daemon:" through
# gettext, so on a host whose locale has a libvirt catalog installed the marker
# comes back translated and this reports a healthy daemon as unreachable. sudo
# keeps LANG/LC_* via env_keep, so the installer inherits the operator's locale.
LIBVIRT_VERSION=""
check_libvirtd() {
  command -v virsh >/dev/null 2>&1 || return 1
  LIBVIRT_VERSION="$(LC_ALL=C virsh -c qemu:///system version --daemon 2>/dev/null \
    | sed -n 's/^Running against daemon:[[:space:]]*\([0-9.]*\).*/\1/p' | head -1)"
  [ -n "$LIBVIRT_VERSION" ]
}

# Firmware descriptors are what make <os firmware='efi'> autoselection work; the
# agent falls back to explicit firmware paths without them.
check_firmware_descriptors() { compgen -G "/usr/share/qemu/firmware/*.json"; }

preflight() {
  [ "$RUN_PREFLIGHT" -eq 1 ] || return 0
  PREFLIGHT_OK=1
  log "Host preflight:"
  check_present "qemu-img" "install qemu-utils" command -v qemu-img
  if [ "$OS" = "linux" ]; then
    check_present "genisoimage (cloud-init seed)" \
      "install genisoimage; without it creating a VM that needs a cloud-init seed fails" check_iso_tool
  fi
  check_present "rbd (Ceph client)" \
    "install ceph-common; without it this host does not advertise Ceph-backed volumes" \
    command -v rbd
  if [ "$OS" = "linux" ]; then
    check_present "/dev/kvm (hardware acceleration)" \
      "no KVM — hardware acceleration off; VMs fall back to slow emulation" check_kvm
    check_present "swtpm" \
      "install swtpm swtpm-tools; without it this host cannot run VMs with a TPM 2.0 (Windows 11/Server 2025)" \
      command -v swtpm
    check_present "libvirtd (qemu:///system)" \
      "install libvirt-daemon-system libvirt-clients and start ${LIBVIRT_SOCKET_UNIT:-libvirtd.socket}; the agent manages VMs through libvirtd" \
      check_libvirtd
    # Reported separately from presence: the message has to name the version
    # found, and an old-but-running libvirt is a different problem from a
    # missing one — it needs a newer distro, not a package install.
    if [ -n "$LIBVIRT_VERSION" ] && ! version_ge "$LIBVIRT_VERSION" "$LIBVIRT_MIN_VERSION"; then
      echo "    [MISS] libvirt >= ${LIBVIRT_MIN_VERSION} (found ${LIBVIRT_VERSION}) — VM checkpoints need internal"
      echo "           snapshots of UEFI guests, which libvirt only supports from 10.9 and only"
      echo "           reliably from ${LIBVIRT_MIN_VERSION}. Ubuntu 24.04 ships 10.0.0 and is not a supported"
      echo "           hypervisor host; use Ubuntu 26.04 (libvirt 12.0.0) or another distro at ${LIBVIRT_MIN_VERSION}+."
      PREFLIGHT_OK=0
    elif [ -n "$LIBVIRT_VERSION" ] \
      && ! version_ge "$LIBVIRT_VERSION" "$LIBVIRT_NAMESPACED_RBD_MIN_VERSION"; then
      echo "    [NOTE] libvirt ${LIBVIRT_VERSION} supports local QEMU disks, but namespaced RBD QEMU"
      echo "           attachment needs ${LIBVIRT_NAMESPACED_RBD_MIN_VERSION}+; this agent keeps Ceph placement dark."
      echo "           Firecracker/krbd-only Ceph hosts do not require libvirt."
    fi
    check_present "QEMU firmware descriptors (/usr/share/qemu/firmware)" \
      "install ovmf/qemu-efi-aarch64; without the JSON descriptors libvirt cannot autoselect UEFI firmware" \
      check_firmware_descriptors
  fi
  if [ "$NETWORK_MODE" = "ovn" ] && [ "$OS" = "linux" ]; then
    check_present "ip (iproute2)"    "install iproute2"           command -v ip
    check_present "ovs-vsctl (OVS)"  "install openvswitch-switch" command -v ovs-vsctl
    check_present "ovn-appctl (OVN)" "install ovn-host"           command -v ovn-appctl
    check_present "vtysh (FRR)"      "install frr frr-pythontools; a host at a BGP site needs it" command -v vtysh
    # Advisory here as in the agent's own preflight, but worth naming the reach:
    # the control plane withholds a network's resolver unless every agent in the
    # site can serve one, so this host missing CoreDNS holds the whole site back.
    check_present "coredns (per-network DNS resolver)" \
      "rerun this installer, or install CoreDNS to ${BIN_DIR}/coredns" test -x "${BIN_DIR}/coredns"
  fi
  if [ "$PREFLIGHT_OK" -eq 0 ]; then
    warn "some host dependencies are missing (see [MISS] above); the agent will run but may report reduced capacity"
  fi
}

preflight

# --- systemd unit ------------------------------------------------------------

install_unit() {
  # Shared traversal is also required under manual/container supervisors.
  # Do not recursively chmod secret-bearing children or backing storage.
  if [ "$(id -u)" -eq 0 ] || [ -w "$STRATO_STATE_DIR" ] || [ -w "$(dirname "$STRATO_STATE_DIR")" ]; then
    install -d -m 0711 "$STRATO_STATE_DIR"
  else
    # Preserve the supported unprivileged binary-only installation flow.
    warn "state root requires a privileged install before running the agent"
  fi
  [ "$USE_SYSTEMD" -eq 1 ] || { log "Skipping systemd unit (--no-systemd)"; return 0; }
  if ! command -v systemctl >/dev/null 2>&1; then
    warn "systemctl not found; skipping systemd unit. Run 'strato-agent' under your init/supervisor of choice."
    USE_SYSTEMD=0
    return 0
  fi
  install -d "$STRATO_CONF_DIR"
  log "Installing $UNIT_FILE"
  # The agent's mTLS credential comes from spire-agent's Workload API, so it
  # must not start without it.
  local unit_deps="network-online.target spire-agent.service"
  local unit_requires="Requires=spire-agent.service"
  local unit_wants="network-online.target"
  # libvirtd is ordered but not required: a node reboot must not race the agent
  # ahead of the daemon it manages VMs through, while a libvirt that fails to
  # start should leave the agent up and complaining (its preflight names the
  # problem) rather than dead with it.
  [ -n "$LIBVIRT_SOCKET_UNIT" ] || detect_libvirt_units
  if [ -n "$LIBVIRT_SOCKET_UNIT" ]; then
    unit_deps="$unit_deps $LIBVIRT_SOCKET_UNIT"
    unit_wants="$unit_wants $LIBVIRT_SOCKET_UNIT"
  fi
  # At a BGP site this host may reach the control plane only through FRR. Ordered
  # but not wanted, so that an operator who turned FRR off keeps it off.
  [ "$NETWORK_MODE" != "ovn" ] || unit_deps="$unit_deps frr.service"
  cat > "$UNIT_FILE" << EOF
[Unit]
Description=Strato Agent
Documentation=https://github.com/${REPO}/blob/main/docs/deployment/agents.md
After=${unit_deps}
Wants=${unit_wants}
${unit_requires}

[Service]
ExecStart=${STRATO_AGENT_BIN} run --config-file ${CONFIG_FILE} --agent-id ${AGENT_NAME}
Restart=on-failure
RestartSec=10
# The agent manages VMs, TAP devices, and KVM, so it needs broad host access;
# avoid the aggressive sandbox directives that would break those.
#
# KillMode=process is load-bearing, not a tuning knob. Hypervisor processes
# (QEMU, Firecracker) are spawned as children of the agent and therefore live
# in this unit's cgroup; the default KillMode=control-group signals the whole
# cgroup on stop, so every restart — including the automatic one from
# Restart=on-failure — would SIGKILL every VM on the host. VMs are meant to
# outlive the agent: the persisted VM manifest exists precisely so a restarted
# agent re-adopts the hypervisor processes it left running. Signal only the
# agent itself.
KillMode=process
# Each connection from a guest to the site's S3 gateway takes two.
LimitNOFILE=8192:524288
# Graceful shutdown takes seconds. Don't sit in final-sigterm for the 90s
# default if something in the process ever fails to exit.
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

install_unit

# --- SPIRE node identity (SPIRE mode only) ------------------------------------
# Ported from the former strato-node-bootstrap.sh: attest this node to the
# SPIRE server with the one-time join token, then serve the Workload API that
# the strato-agent (and spiffe-helper) draw SVIDs from.

render_spire_guest_identity_config() {
  local enabled="$1" trust_domain="$2" agent_name="$3" admin_socket="$4"
  [ "$enabled" -eq 1 ] || return 0

  cat << EOF
    # Keep the admin socket outside the Workload API socket directory. SPIRE
    # refuses to start when it is in or below that directory, so
    # /var/run/spire/sockets/admin.sock is invalid even though it looks tidier.
    admin_socket_path = "$admin_socket"
    # Delegation is granted to strato-agent's workload SVID, not this node's
    # spiffe://.../node/... identity.
    authorized_delegates = ["spiffe://${trust_domain}/agent/${agent_name}"]
EOF
}

# The host of host:port. An IPv6 address loses its brackets, because spire-agent
# adds them itself.
spire_server_host() {
  local host="${1%:*}"
  host="${host#[}"
  printf '%s' "${host%]}"
}

setup_spire() {
  local host port="${SPIRE_SERVER_ADDRESS##*:}"
  host="$(spire_server_host "$SPIRE_SERVER_ADDRESS")"
  [ "$host" != "$port" ] || die "--spire-server-address must be host:port"

  reset_spire_data_dir_if_reenrolling

  mkdir -p "$SPIRE_CONF_DIR" "$SPIRE_DATA_DIR" "$SPIRE_SOCKET_DIR"
  if [ "$ENABLE_GUEST_IDENTITY" -eq 1 ]; then
    # The admin socket is a root-only host capability. Keep its parent private;
    # only the separate Workload API socket directory is shared with consumers.
    chown root:root "$SPIRE_RUNTIME_DIR"
    chmod 0700 "$SPIRE_RUNTIME_DIR"
  fi

  local bootstrap_line guest_identity_config
  if [ -n "$TRUST_BUNDLE" ]; then
    [ "$TRUST_BUNDLE" -ef "$SPIRE_CONF_DIR/bundle.pem" ] || cp "$TRUST_BUNDLE" "$SPIRE_CONF_DIR/bundle.pem"
    bootstrap_line='trust_bundle_path = "'"$SPIRE_CONF_DIR"'/bundle.pem"'
  else
    log "No --trust-bundle given; using insecure_bootstrap (trust-on-first-use)"
    bootstrap_line='insecure_bootstrap = true'
  fi
  guest_identity_config="$(render_spire_guest_identity_config \
    "$ENABLE_GUEST_IDENTITY" "$TRUST_DOMAIN" "$AGENT_NAME" "$SPIRE_ADMIN_SOCKET")"

  log "Writing $SPIRE_CONF_DIR/agent.conf"
  cat > "$SPIRE_CONF_DIR/agent.conf" << EOF
agent {
    data_dir = "$SPIRE_DATA_DIR"
    # A healthy spire-agent has nothing to say between SVID rotations, and one
    # of these ships alongside every node — keep the steady state silent and
    # raise this by hand when debugging attestation.
    log_level = "WARN"
    server_address = "$host"
    server_port = "$port"
    socket_path = "$SPIRE_SOCKET"
$guest_identity_config
    trust_domain = "$TRUST_DOMAIN"
    # Single-use: redeemed on first attestation, ignored once this node has
    # its SVID. Re-provision with a fresh token if the node is wiped.
    join_token = "$JOIN_TOKEN"
    $bootstrap_line
}

plugins {
    NodeAttestor "join_token" {}

    KeyManager "disk" {
        plugin_data {
            directory = "$SPIRE_DATA_DIR"
        }
    }

    WorkloadAttestor "unix" {
        plugin_data {
            discover_workload_path = true
        }
    }
}
EOF
  chmod 600 "$SPIRE_CONF_DIR/agent.conf"

  if [ "$USE_SYSTEMD" -eq 1 ]; then
    log "Installing spire-agent.service"
    cat > "$SPIRE_UNIT_FILE" << EOF
[Unit]
Description=SPIRE Agent
After=network-online.target frr.service
Wants=network-online.target

[Service]
ExecStart=${BIN_DIR}/spire-agent run -config ${SPIRE_CONF_DIR}/agent.conf
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    # Restart, not `enable --now`: this function has just rewritten agent.conf
    # with a new join token, server address, and trust domain, and an already
    # running spire-agent would keep serving the previous SVID from its Workload
    # API. strato-agent would then restart into the new control-plane URL while
    # still presenting the old identity — re-enrollment would fail.
    systemctl enable spire-agent.service
    systemctl restart spire-agent.service
  else
    log "Starting spire-agent in the background (no systemd)"
    nohup "${BIN_DIR}/spire-agent" run -config "$SPIRE_CONF_DIR/agent.conf" \
      >> /var/log/spire-agent.log 2>&1 &
  fi

  log "Waiting for the Workload API socket at $SPIRE_SOCKET"
  for _ in $(seq 1 30); do
    [ -S "$SPIRE_SOCKET" ] && break
    sleep 1
  done
  [ -S "$SPIRE_SOCKET" ] || die "spire-agent did not create $SPIRE_SOCKET within 30s (join token expired or SPIRE server unreachable?)"
}

# --- telemetry: Alloy + spiffe-helper (SPIRE mode, systemd only) ---------------
# Alloy collects node metrics (node_exporter set) and the strato/spire journal
# units, and pushes them to the control plane's Envoy mTLS listener
# (/ingest/metrics -> Prometheus, /ingest/logs -> Loki). Its client credential
# is this node's SVID; Alloy cannot speak the Workload API, so spiffe-helper
# materializes the SVID as rotating PEM files that Alloy re-reads on each TLS
# handshake.

# Where Alloy listens for the agent's own metrics, on the loopback address only.
AGENT_OTLP_ADDRESS="127.0.0.1:4318"

# The part of config.alloy that receives the agent's own metrics.
agent_otlp_receiver() {
  cat << EOF
// The agent's own measurements: how long its work takes and how often it fails.
// The agent sends them here, on this host only, and needs no credentials for it.
otelcol.receiver.otlp "strato_agent" {
  http {
    endpoint = "${AGENT_OTLP_ADDRESS}"
  }

  output {
    metrics = [otelcol.exporter.prometheus.strato_agent.input]
  }
}

otelcol.exporter.prometheus "strato_agent" {
  include_scope_labels = false
  forward_to           = [prometheus.remote_write.strato.receiver]
}
EOF
}

# Adds that part to a config.alloy from before it existed (STR-462). Without it,
# re-running the installer on such a host would never turn the metrics on.
#
# Only to a file this script wrote that still sends metrics where the part
# expects. One that names any OpenTelemetry component, even in a comment, was
# decided on by the operator. Adding a second one of the same name would also
# keep Alloy from starting, and with it the host's metrics and logs.
add_agent_otlp_receiver() {
  local alloy_config="$1"
  [ "$INSTALL_TELEMETRY" -eq 1 ] || return 0
  grep -q '^// Written by install.sh' "$alloy_config" 2>/dev/null || return 0
  grep -q '^prometheus\.remote_write "strato"' "$alloy_config" || return 0
  ! grep -q -e 'otelcol\.' -e ':4318' "$alloy_config" || return 0
  log "Adding the receiver for the agent's metrics to $alloy_config (previous version: $alloy_config.before-agent-metrics)"
  cp -p "$alloy_config" "$alloy_config.before-agent-metrics"
  { echo; agent_otlp_receiver; } >> "$alloy_config"
}

# Whether an OTLP receiver in this config.alloy listens for HTTP where the agent
# sends. An operator's own can use another port, or none: Alloy's default is 4318.
has_agent_otlp_receiver() {
  [ -f "$1" ] || return 1
  awk '
    # Strip comments only outside strings. Keep endpoint literals for
    # matching but hide quoted braces and escaped quotes from the parser.
    function code(line,    out, i, c, pair) {
      for (i = 1; i <= length(line); i++) {
        c = substr(line, i, 1)
        pair = substr(line, i, 2)
        if (comment) {
          if (pair == "*/") { comment = 0; i++ }
        } else if (quote != "") {
          if (quote == "\"" && c == "\\") { out = out "_"; i++; continue }
          if (c == quote) quote = ""
          out = out (c ~ /[{}]/ ? "_" : c)
        } else if (pair == "//") {
          break
        } else if (pair == "/*") {
          comment = 1; i++; out = out " "
        } else {
          if (c == "\"" || c == "`") quote = c
          out = out c
        }
      }
      return out
    }
    { $0 = code($0) }
    !depth && /^[[:space:]]*otelcol\.receiver\.otlp/ { receiver = 1 }
    !receiver { next }
    depth <= 1 && /(^|[[:space:]{])http[[:space:]]*[{]/ { http = 1; ok = 1 }
    # An address that is not written out here, such as sys.env(...), is unknown.
    http && /(^|[[:space:]{])endpoint[[:space:]]*=/ {
      ok = /endpoint[[:space:]]*=[[:space:]]*"(127\.0\.0\.1|0\.0\.0\.0|localhost|\[::\])?:4318"/
    }
    {
      line = $0
      depth += gsub(/[{]/, "", line) - gsub(/[}]/, "", line)
      if (http && depth <= 1) { if (ok) found = 1; http = 0 }
      if (depth <= 0) { receiver = 0; depth = 0 }
    }
    END { exit !found }
  ' "$1"
}

# Tells the agent to send its metrics to Alloy, if Alloy listens for them.
#
# An environment variable in a drop-in rather than a section in config.toml: an
# agent from before STR-462 ignores the variable, but refuses to start on a
# section it does not know. That agent can be one this script was asked to
# install, or one that an update went back to.
write_agent_telemetry() {
  local alloy_config="$1" agent_config="$2" dropin="$3"
  # An earlier run's answer may no longer hold.
  rm -f "$dropin"
  [ "$INSTALL_TELEMETRY" -eq 1 ] || return 0
  # A section that sets only something else, such as traces_endpoint, names no
  # place for the metrics.
  if awk '
    /^[[:space:]]*\[/ { telemetry = /^[[:space:]]*\[telemetry\]/ }
    telemetry && /^[[:space:]]*(otlp_endpoint|metrics)[[:space:]]*=/ { found = 1 }
    END { exit !found }
  ' "$agent_config" 2>/dev/null; then
    log "$agent_config says where the agent's metrics go; leaving them to it"
    return 0
  fi
  if grep -qs '^[[:space:]]*Environment=.*TELEMETRY_OTLP_ENDPOINT=' "$(dirname "$dropin")"/*.conf; then
    log "A drop-in in $(dirname "$dropin") says where the agent's metrics go; leaving them to it"
    return 0
  fi
  if ! has_agent_otlp_receiver "$alloy_config"; then
    warn "$alloy_config has no OTLP/HTTP receiver on $AGENT_OTLP_ADDRESS, so the agent's own metrics are not sent. To add one, see \"Agent metrics\" in docs/deployment/agents.md"
    return 0
  fi
  mkdir -p "$(dirname "$dropin")"
  cat > "$dropin" << EOF
# Written by install.sh: sends the agent's own metrics to Alloy on this host.
# A setting here wins over [telemetry] in the agent's config. To use that
# section's otlp_endpoint instead, set it and re-run the installer, or remove
# this file.
[Service]
Environment=TELEMETRY_OTLP_ENDPOINT=http://${AGENT_OTLP_ADDRESS}
EOF
}

# Earlier versions of this script ran Strato's Alloy as alloy.service, with its
# config in /etc/alloy. Grafana's package uses the same names, so on a host that
# had it, the operator's own Alloy no longer ran.
move_old_alloy() {
  local old_conf="$OLD_ALLOY_CONF_DIR/config.alloy" conf="$ALLOY_CONF_DIR/config.alloy"
  grep -qsxF 'Description=Grafana Alloy (Strato host telemetry)' "$OLD_ALLOY_UNIT_FILE" || return 0
  log "Moving Strato's Alloy from alloy.service to $(basename "$ALLOY_UNIT_FILE")"
  systemctl disable --now alloy.service 2>/dev/null || warn "could not stop alloy.service"
  rm -f "$OLD_ALLOY_UNIT_FILE"
  systemctl daemon-reload
  log "Strato no longer uses ${BIN_DIR}/alloy; delete it if nothing else does"
  if grep -qs -e '^// Written by install.sh' -e '/ingest/metrics' "$old_conf"; then
    # With its data comes what it has read of the journal so far.
    if [ -d "$OLD_ALLOY_DATA_DIR" ] && [ ! -e "$ALLOY_DATA_DIR" ]; then
      mkdir -p "$(dirname "$ALLOY_DATA_DIR")"
      mv "$OLD_ALLOY_DATA_DIR" "$ALLOY_DATA_DIR"
    fi
    if [ ! -f "$conf" ]; then
      mkdir -p "$ALLOY_CONF_DIR"
      sed "s|$OLD_ALLOY_DATA_DIR/|$ALLOY_DATA_DIR/|g" "$old_conf" > "$conf"
      mv "$old_conf" "$old_conf.moved-to-strato"
      log "Its config, with your changes, is now $conf"
    fi
  elif [ -f "$old_conf" ]; then
    warn "$old_conf isn't Strato's, so it stays. To run your own Alloy again: systemctl enable --now alloy.service"
  fi
}

write_telemetry_config() {
  [ "$INSTALL_TELEMETRY" -eq 1 ] || return 0

  move_old_alloy

  # Basic identity label on every pushed series/stream.
  local agent_name="$AGENT_NAME"

  # Ingest origin: the same Envoy mTLS listener the agent WebSocket uses, over
  # HTTPS. Derived from the control-plane URL unless --ingest-url overrides.
  local ingest="$INGEST_URL"
  if [ -z "$ingest" ]; then
    local cp_url="${CONTROL_PLANE_URL%%\?*}"
    ingest="${cp_url%/agent/ws}"
    case "$ingest" in
      wss://*) ingest="https://${ingest#wss://}" ;;
      ws://*)
        ingest="http://${ingest#ws://}"
        warn "control-plane URL is ws:// (no TLS); telemetry pushes will fail mTLS — pass --ingest-url if the ingest endpoint differs"
        ;;
    esac
  fi

  mkdir -p "$ALLOY_CONF_DIR" "$ALLOY_DATA_DIR" "$HELPER_CONF_DIR"
  # Root-only: spiffe-helper writes the node's private key here.
  install -d -m 0700 "$ALLOY_CERT_DIR"

  log "Writing $HELPER_CONF_DIR/helper.conf"
  cat > "$HELPER_CONF_DIR/helper.conf" << EOF
# Written by install.sh: materializes this node's SVID as PEM files for Alloy.
agent_address = "$SPIRE_SOCKET"
cert_dir = "$ALLOY_CERT_DIR"
svid_file_name = "svid.pem"
svid_key_file_name = "svid_key.pem"
svid_bundle_file_name = "bundle.pem"
# Write the federated domains' roots into bundle.pem alongside our own.
# Alloy pushes to the control plane's Envoy listener. If the control plane is in
# another trust domain than this node, our own roots cannot verify that peer:
# without this, telemetry mTLS fails with an unknown-CA error while the agent's
# own WebSocket keeps working.
include_federated_domains = true
daemon_mode = true
EOF
  chmod 600 "$HELPER_CONF_DIR/helper.conf"

  if [ -f "$ALLOY_CONF_DIR/config.alloy" ]; then
    log "$ALLOY_CONF_DIR/config.alloy already exists; keeping it"
    add_agent_otlp_receiver "$ALLOY_CONF_DIR/config.alloy"
  else
    log "Writing $ALLOY_CONF_DIR/config.alloy (ingest: $ingest, agent: $agent_name)"
    cat > "$ALLOY_CONF_DIR/config.alloy" << EOF
// Written by install.sh; edit freely — re-runs keep your changes.
//
// Host telemetry for the Strato control plane. Authentication is SPIFFE mTLS:
// the cert files below are this node's SVID, kept fresh by spiffe-helper and
// re-read by Alloy on every TLS handshake, so SVID rotation needs no reload.

prometheus.exporter.unix "host" { }

prometheus.scrape "host" {
  targets         = prometheus.exporter.unix.host.targets
  forward_to      = [prometheus.remote_write.strato.receiver]
  scrape_interval = "15s"
}

$(agent_otlp_receiver)

prometheus.remote_write "strato" {
  endpoint {
    url = "${ingest}/ingest/metrics"

    tls_config {
      cert_file = "${ALLOY_CERT_DIR}/svid.pem"
      key_file  = "${ALLOY_CERT_DIR}/svid_key.pem"
      ca_file   = "${ALLOY_CERT_DIR}/bundle.pem"
    }
  }

  external_labels = {
    agent = "${agent_name}",
  }
}

loki.source.journal "strato_agent" {
  matches    = "_SYSTEMD_UNIT=strato-agent.service"
  labels     = { job = "node-journal", unit = "strato-agent" }
  forward_to = [loki.write.strato.receiver]
}

loki.source.journal "spire_agent" {
  matches    = "_SYSTEMD_UNIT=spire-agent.service"
  labels     = { job = "node-journal", unit = "spire-agent" }
  forward_to = [loki.write.strato.receiver]
}

loki.write "strato" {
  endpoint {
    url = "${ingest}/ingest/logs"

    tls_config {
      cert_file = "${ALLOY_CERT_DIR}/svid.pem"
      key_file  = "${ALLOY_CERT_DIR}/svid_key.pem"
      ca_file   = "${ALLOY_CERT_DIR}/bundle.pem"
    }
  }

  external_labels = {
    agent = "${agent_name}",
  }
}
EOF
  fi

  log "Installing spiffe-helper.service and $(basename "$ALLOY_UNIT_FILE")"
  cat > /etc/systemd/system/spiffe-helper.service << EOF
[Unit]
Description=SPIFFE Helper (SVID files for Alloy)
After=spire-agent.service
Wants=spire-agent.service

[Service]
ExecStart=${BIN_DIR}/spiffe-helper -config ${HELPER_CONF_DIR}/helper.conf
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
  cat > "$ALLOY_UNIT_FILE" << EOF
[Unit]
Description=Grafana Alloy (Strato host telemetry)
After=network-online.target spiffe-helper.service
Wants=network-online.target spiffe-helper.service

[Service]
ExecStart=${ALLOY_BIN} run ${ALLOY_CONF_DIR}/config.alloy --storage.path=${ALLOY_DATA_DIR} --server.http.listen-addr=${ALLOY_HTTP_ADDRESS}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

enable_telemetry() {
  [ "$INSTALL_TELEMETRY" -eq 1 ] || return 0
  # Restart rather than `enable --now`, for the same reason as strato-agent
  # below: write_telemetry_config may have just rewritten these units' config
  # (trust domain, SPIRE socket, ingest endpoint), and an already-running
  # spiffe-helper or alloy would otherwise keep the superseded values.
  local alloy_unit; alloy_unit="$(basename "$ALLOY_UNIT_FILE")"
  log "Starting spiffe-helper and $alloy_unit"
  systemctl enable spiffe-helper.service "$alloy_unit"
  systemctl restart spiffe-helper.service "$alloy_unit"
}

# --- agent config + start ----------------------------------------------------

# Write the agent config before starting. The systemd unit passes an explicit
# --config-file, and the agent treats an explicit path as authoritative, so on
# a fresh host the file must exist first. This is also the only place the
# selected network mode is persisted — without it the agent defaults to OVN
# even when installed with --network-mode user.
# Replace `key = "..."` inside config.toml, or insert it directly under the
# [spiffe] header when absent. Used for the handful of values a re-enrollment
# must refresh — everything else in an existing config is left to the operator.
#
# awk rather than sed throughout: this only ever runs against a config the
# operator may have hand-edited, and awk lets the value be passed as data
# instead of interpolated into a sed replacement, where a `|` or `&` in the
# value would corrupt the result. Both branches also stop after the first
# match, so a key that appears twice is not rewritten twice.
#
# The value arrives through ENVIRON rather than `awk -v`, which expands
# backslash escapes in its assignment (`a\db` would lose the `\d`). Neither a
# trust domain nor a SPIFFE ID can contain a backslash, so this is belt and
# braces — but it costs nothing and keeps the function honest about being a
# verbatim writer.
set_spiffe_key() {
  local key="$1" value="$2"
  if grep -q "^[[:space:]]*${key}[[:space:]]*=" "$CONFIG_FILE"; then
    local current
    current="$(sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\"\(.*\)\".*/\1/p" "$CONFIG_FILE" | head -1)"
    [ "$current" != "$value" ] || return 0
    log "Updating ${key} in $CONFIG_FILE ($current -> $value)"
    # Write through a temp file: in-place editing spelling differs GNU vs BSD.
    SPIFFE_KEY="$key" SPIFFE_VALUE="$value" awk '
      BEGIN { key = ENVIRON["SPIFFE_KEY"]; value = ENVIRON["SPIFFE_VALUE"] }
      !done && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" { print key " = \"" value "\""; done = 1; next }
      { print }
    ' "$CONFIG_FILE" > "$CONFIG_FILE.tmp" && mv "$CONFIG_FILE.tmp" "$CONFIG_FILE"
  else
    log "Adding ${key} to $CONFIG_FILE"
    # Directly under the [spiffe] header rather than at EOF: this branch only
    # runs for a config that already existed, so a table the operator added
    # after [spiffe] would otherwise silently capture the key.
    SPIFFE_KEY="$key" SPIFFE_VALUE="$value" awk '
      BEGIN { key = ENVIRON["SPIFFE_KEY"]; value = ENVIRON["SPIFFE_VALUE"] }
      { print }
      !done && $0 ~ /^[[:space:]]*\[spiffe\][[:space:]]*$/ { print key " = \"" value "\""; done = 1 }
    ' "$CONFIG_FILE" > "$CONFIG_FILE.tmp" && mv "$CONFIG_FILE.tmp" "$CONFIG_FILE"
    # write_config already refuses a config with no [spiffe] section, so the
    # insert above finds its anchor. Fall back to appending rather than
    # silently dropping the key if that ever stops being true.
    grep -q "^[[:space:]]*${key}[[:space:]]*=" "$CONFIG_FILE" \
      || printf '%s = "%s"\n' "$key" "$value" >> "$CONFIG_FILE"
  fi
}

write_config() {
  install -d "$STRATO_CONF_DIR"
  local cp_url="${CONTROL_PLANE_URL%%\?*}"
  if [ -f "$CONFIG_FILE" ]; then
    # Fail fast on a stale agent config. A leftover file without a [spiffe]
    # section (e.g. from an install that predates SPIFFE-only auth) would
    # silently leave the agent connecting with no client certificate — the
    # mTLS handshake then fails at the proxy with an opaque TLS error.
    if ! grep -q '^\[spiffe\]' "$CONFIG_FILE"; then
      die "$CONFIG_FILE exists but has no [spiffe] section (it predates SPIFFE onboarding). Remove it (sudo rm $CONFIG_FILE) and re-run, or add a [spiffe] block manually."
    fi

    # Reinstall. Re-running the bootstrap command is exactly how an operator
    # re-enrolls against a new control plane or a changed mTLS endpoint, and the
    # command carries that URL — but the systemd unit passes no URL override, so
    # leaving the old value here would silently keep the agent dialing the
    # previous host. Update that one key and leave any hand-edits alone.
    if grep -q '^[[:space:]]*control_plane_url[[:space:]]*=' "$CONFIG_FILE"; then
      local current
      current="$(sed -n 's/^[[:space:]]*control_plane_url[[:space:]]*=[[:space:]]*"\(.*\)".*/\1/p' "$CONFIG_FILE" | head -1)"
      if [ "$current" != "$cp_url" ]; then
        log "Updating control_plane_url in $CONFIG_FILE ($current -> $cp_url)"
        # Write through a temp file: in-place sed spelling differs GNU vs BSD.
        sed "s|^[[:space:]]*control_plane_url[[:space:]]*=.*|control_plane_url = \"$cp_url\"|" \
          "$CONFIG_FILE" > "$CONFIG_FILE.tmp" && mv "$CONFIG_FILE.tmp" "$CONFIG_FILE"
      fi
    else
      # Bare keys must precede the first table, so prepend rather than append.
      log "Adding control_plane_url to $CONFIG_FILE"
      printf 'control_plane_url = "%s"\n' "$cp_url" | cat - "$CONFIG_FILE" > "$CONFIG_FILE.tmp" \
        && mv "$CONFIG_FILE.tmp" "$CONFIG_FILE"
    fi
    # The trust domain and the pinned control-plane identity must track the
    # bootstrap command for the same reason control_plane_url does — and more
    # urgently, because re-enrolling into a different organization's trust
    # domain (issue #600) changes both. A stale trust_domain leaves the agent
    # pinning spiffe://<old-domain>/control-plane and refusing every handshake.
    set_spiffe_key trust_domain "$TRUST_DOMAIN"
    if [ -n "$CONTROL_PLANE_SPIFFE_ID" ]; then
      set_spiffe_key control_plane_spiffe_id "$CONTROL_PLANE_SPIFFE_ID"
    fi

    log "$CONFIG_FILE already existed; other settings left as-is (ensure the [spiffe] block is correct)"
    write_host_uplink
    return 0
  fi
  log "Writing $CONFIG_FILE (network_mode = ${NETWORK_MODE})"
  # The agent's name is not a config-file field: it comes from --agent-id on
  # the command line (defaulting to the hostname), which the systemd unit above
  # pins to the enrolled name. The agent dials control_plane_url with it as the
  # ?name= query parameter and the control plane resolves the enrollment by it.
  #
  # control_plane_spiffe_id is only written when the operator overrode it:
  # unset, the agent pins the conventional spiffe://<trust-domain>/control-plane.
  local cp_spiffe_id_line=""
  if [ -n "$CONTROL_PLANE_SPIFFE_ID" ]; then
    cp_spiffe_id_line='control_plane_spiffe_id = "'"$CONTROL_PLANE_SPIFFE_ID"'"'
  fi
  cat > "$CONFIG_FILE" << EOF
control_plane_url = "$cp_url"
network_mode = "$NETWORK_MODE"

# The agent presents its SVID from the Workload API as the mTLS client
# certificate; the control plane maps it back to this node's identity. The
# agent in turn pins the control plane's SPIFFE ID on every connection
# (control_plane_spiffe_id; defaults to spiffe://<trust_domain>/control-plane).
[spiffe]
enabled = true
trust_domain = "$TRUST_DOMAIN"
workload_api_socket_path = "$SPIRE_SOCKET"
source_type = "workload_api"
$cp_spiffe_id_line
EOF
  write_host_uplink
}

# Adds the --uplink flags to the agent's config. A section that is already there
# is the operator's, and FRR's first config comes from it.
write_host_uplink() {
  [ "${#UPLINK_LINKS[@]}" -gt 0 ] || return 0
  if grep -q '^[[:space:]]*\[host_uplink\]' "$CONFIG_FILE"; then
    warn "$CONFIG_FILE already has a [host_uplink] section; using that instead of the --uplink flags"
    return 0
  fi
  local link links=""
  for link in "${UPLINK_LINKS[@]}"; do links="$links${links:+, }\"$link\""; done
  log "Adding [host_uplink] to $CONFIG_FILE"
  {
    printf '\n[host_uplink]\nloopback = "%s"\n' "$UPLINK_LOOPBACK"
    [ -z "$UPLINK_LOOPBACK6" ] || printf 'loopback6 = "%s"\n' "$UPLINK_LOOPBACK6"
    printf 'links = [%s]\n' "$links"
  } >> "$CONFIG_FILE"
}

write_config

# Starts FRR, and gives it a first config when there are --uplink flags. The
# agent does the work, so that this config and the ones it writes later match.
setup_frr() {
  [ "$NETWORK_MODE" = "ovn" ] || return 0
  if ! command -v vtysh >/dev/null 2>&1; then
    warn "FRR is not installed; a host at a BGP site needs it"
    return 0
  fi
  local arguments=(setup-frr --config-file "$CONFIG_FILE")
  [ -z "$UPLINK_AS_NUMBER" ] || arguments+=(--as-number "$UPLINK_AS_NUMBER")
  log "Setting up FRR"
  "$STRATO_AGENT_BIN" "${arguments[@]}" \
    || warn "FRR is not set up (see above). Once that is fixed, run: $STRATO_AGENT_BIN ${arguments[*]}"
}

setup_frr

# After FRR: at a BGP site the SPIRE server may be reachable only through it,
# and setup_spire waits for this node to attest.
setup_spire
write_telemetry_config
if [ "$USE_SYSTEMD" -eq 1 ]; then
  write_agent_telemetry "$ALLOY_CONF_DIR/config.alloy" "$CONFIG_FILE" \
    /etc/systemd/system/strato-agent.service.d/50-telemetry.conf
  systemctl daemon-reload
fi

# With no unit to read it from, a later credential renewal checks this.
if [ -w "$STRATO_STATE_DIR" ]; then
  printf '%s\n' "$AGENT_NAME" > "$AGENT_NAME_FILE"
fi

record_applied_version() {
  APPLIED_VERSION="$("$STRATO_AGENT_BIN" --version 2>/dev/null | awk '{ print $1; exit }')" || true
  save_choices
}

if [ "$USE_SYSTEMD" -eq 1 ]; then
  # `enable --now` only *starts* a unit, so on a rerun an already-active agent
  # keeps running the old binary against the previous control_plane_url — and
  # re-running this installer to move a node to a new control plane is exactly
  # when that matters. `restart` starts a stopped unit and restarts a running
  # one, covering fresh installs and reinstalls alike.
  # Finish every fallible companion-unit operation before the agent can attest
  # and register. Alloy buffers until the SVID files appear.
  enable_telemetry
  log "Starting strato-agent"
  systemctl enable strato-agent.service
  systemctl restart strato-agent.service
  log "Done. Follow along with: journalctl -fu strato-agent"
else
  log "Install complete (no systemd unit installed). Start the agent with:"
  log "  ${STRATO_AGENT_BIN} run --config-file ${CONFIG_FILE} --agent-id ${AGENT_NAME}"
  log "spire-agent must be running first — it supplies the agent's SVID."
fi

record_applied_version
