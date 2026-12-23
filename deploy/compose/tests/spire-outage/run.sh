#!/usr/bin/env bash
# Checks that the control-plane SPIRE agent rejoins by itself after an outage
# longer than its certificate lasts (STR-424).
#
# Runs the deployment's own SPIRE services and scripts in a separate, disposable
# Compose project, with one-minute certificates. Needs Docker and about three
# minutes, so CI does not run it.
#
#   bash deploy/compose/tests/spire-outage/run.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PROJECT=strato-spire-outage-test
WORK_DIR="$(mktemp -d)"
FAILURES=0
CASES=0
# shellcheck disable=SC1091
. "$SCRIPT_DIR/../../../tests/lib.sh"

# The deployment's .env and any COMPOSE_* setting must not reach this project:
# it is removed with its volumes at the end.
unset COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_PROFILES COMPOSE_ENV_FILES
# Placeholders for the variables that have no default. No service here uses them.
grep -oE '\$\{[A-Z_]+(\}|:\?)' "$COMPOSE_DIR/docker-compose.yml" |
  sed -E 's/^\$\{([A-Z_]+).*/\1=unused/' | sort -u > "$WORK_DIR/env"
compose() {
  docker compose -p "$PROJECT" --env-file "$WORK_DIR/env" \
    -f "$COMPOSE_DIR/docker-compose.yml" -f "$SCRIPT_DIR/docker-compose.yml" "$@"
}
cleanup() {
  compose down -v -t 1 >/dev/null 2>&1
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# A certificate for Envoy, valid now. Prints ok, or the agent's last error.
served() {
  local out
  if out="$(compose exec -T client spire-agent api fetch x509 \
      -socketPath /run/spire/agent/sockets/workload.sock -timeout 3s 2>&1)" \
    && [[ "$out" == *"spiffe://strato.local/control-plane"* ]]; then
    echo ok
  else
    compose logs --tail 5 spire-agent-cp 2>&1 | grep -o 'error=.*' | tail -1
  fi
}
served_within() { # <seconds>
  local result="" deadline=$((SECONDS + $1))
  while [ "$SECONDS" -lt "$deadline" ]; do
    result="$(served)"
    [ "$result" = ok ] && break
    sleep 1
  done
  echo "${result:-no certificate}"
}
container() { compose ps -aq "$1"; }
aliases() {
  compose exec -T spire-server spire-server entry show \
    -spiffeID spiffe://strato.local/cp-node 2>/dev/null | grep -c '^Entry ID'
}

echo '# First start'
compose up -d spire-agent-cp client >"$WORK_DIR/up.log" 2>&1 || { cat "$WORK_DIR/up.log" >&2; exit 1; }
check 'Envoy gets a certificate' ok "$(served_within 45)"

echo '# Both down for longer than the certificate lasts, as when the host is off'
docker kill "$(container spire-agent-cp)" "$(container spire-server)" >/dev/null
sleep 65
# docker start, not compose up: a reboot does not run the bootstrap again.
docker start "$(container spire-agent-cp)" "$(container spire-server)" >/dev/null
check 'the agent rejoins' ok "$(served_within 45)"

echo '# Only the SPIRE server down for longer than the certificate lasts'
docker stop -t 1 "$(container spire-server)" >/dev/null
sleep 65
check 'the certificate has expired' no "$([ "$(served)" = ok ] && echo yes || echo no)"
docker start "$(container spire-server)" >/dev/null
check 'the agent rejoins' ok "$(served_within 75)"

echo '# A plain restart'
docker restart -t 1 "$(container spire-agent-cp)" >/dev/null
check 'the agent rejoins' ok "$(served_within 45)"
check 'earlier node identities are gone' 1 "$(aliases)"

echo
if [ "$FAILURES" -eq 0 ]; then echo "All $CASES checks passed."; else echo "$FAILURES of $CASES checks failed." >&2; fi
exit $((FAILURES > 0))
