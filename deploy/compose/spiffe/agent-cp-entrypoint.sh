#!/usr/bin/env bash
# Control-plane-side SPIRE agent entrypoint.
#
# Waits for the bootstrap handoff, attests with a join token it mints itself,
# writes the agent config, and runs spire-agent. Its only job is to serve
# Envoy's SDS: the control-plane server SVID (spiffe://strato.local/control-plane)
# and the trust bundle used to validate agent client certs. Attests Envoy by
# unix uid.
#
# A join token works once, and an agent that was down for longer than its
# certificate lasts has to attest again. A token handed over by the bootstrap
# would be spent by then, and the bootstrap does not run on a reboot, so this
# asks the server for a new one on every start (STR-424).
set -euo pipefail

SERVER_SOCK=/tmp/spire-server/private/api.sock
TRUST_DOMAIN=strato.local
CP_NODE="spiffe://${TRUST_DOMAIN}/cp-node"
HANDOFF=/handoff
DATA_DIR=/var/lib/spire/agent
RUN_DIR=/run/spire/agent
SOCKET_DIR=/run/spire/agent/sockets
CONF="$RUN_DIR/agent.conf"

log() { echo "==> $*"; }

log "Waiting for bootstrap handoff at ${HANDOFF}/ready"
for _ in $(seq 1 120); do [ -f "$HANDOFF/ready" ] && break; sleep 1; done
[ -f "$HANDOFF/ready" ] || { echo "error: handoff never became ready" >&2; exit 1; }

mkdir -p "$DATA_DIR" "$SOCKET_DIR" "$RUN_DIR"

server() { spire-server "$@" -socketPath "$SERVER_SOCK"; }

# Each token adds an entry that maps its agent to CP_NODE. List the earlier ones
# here and delete them only once this attempt has all it needs: the stored
# identity works through one of them, and the fallback below may still need it.
OLD_ENTRIES=""
prepare_attestation() {
  local entries
  entries="$(server entry show -spiffeID "$CP_NODE" 2>/dev/null)" || return 1
  OLD_ENTRIES="$(awk '/^Entry ID/{print $NF}' <<<"$entries")"
  server bundle show -format pem > "$RUN_DIR/bundle.pem" 2>/dev/null || return 1
  JOIN_TOKEN="$(server token generate -spiffeID "$CP_NODE" -ttl 600 2>/dev/null | awk '/Token:/{print $2}')"
  [ -n "$JOIN_TOKEN" ]
}

JOIN_TOKEN=""
log "Requesting a join token for ${CP_NODE}"
for _ in $(seq 1 30); do prepare_attestation && break; sleep 1; done
if [ -n "$JOIN_TOKEN" ]; then
  # Attest from scratch. The stored certificate may have expired, and the
  # stored bundle may predate the server's current CA.
  find "$DATA_DIR" -mindepth 1 -delete
  # One that stays behind because the server just went away maps an identity
  # that is now gone, and the next start removes it.
  for id in $OLD_ENTRIES; do
    server entry delete -entryID "$id" >/dev/null 2>&1 || true
  done
else
  # The stored identity may still be valid, and if not, the agent exits and the
  # next start asks again.
  log "SPIRE server unavailable; starting with the stored identity"
  cp "$HANDOFF/bundle.pem" "$RUN_DIR/bundle.pem"
fi

# discover_workload_path is off: we select Envoy by uid only, so there is no
# need to read the caller's executable path. Resolving the caller's uid still
# requires /proc access to its PID, which is why this agent runs with
# pid: host (see docker-compose.yml).
cat > "$CONF" <<EOF
agent {
    data_dir = "$DATA_DIR"
    log_level = "INFO"
    server_address = "spire-server"
    server_port = "8085"
    socket_path = "$SOCKET_DIR/workload.sock"
    trust_domain = "$TRUST_DOMAIN"
    join_token = "$JOIN_TOKEN"
    trust_bundle_path = "$RUN_DIR/bundle.pem"

    sds {
        default_svid_name = "default"
        default_bundle_name = "ROOTCA"
    }
}

plugins {
    NodeAttestor "join_token" {}

    KeyManager "disk" {
        plugin_data {
            directory = "$DATA_DIR"
        }
    }

    WorkloadAttestor "unix" {
        plugin_data {
            discover_workload_path = false
        }
    }
}
EOF

log "Starting spire-agent (control-plane side)"
exec spire-agent run -config "$CONF"
