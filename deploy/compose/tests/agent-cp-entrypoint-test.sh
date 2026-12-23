#!/usr/bin/env bash
# Verifies that spire-agent-cp keeps the SPIRE entries its stored identity works
# through until it has everything a new one needs. spire-outage/run.sh covers
# the same script against a real SPIRE server.
#
#   bash deploy/compose/tests/agent-cp-entrypoint-test.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export FUNCTION_SOURCE="$SCRIPT_DIR/../spiffe/agent-cp-entrypoint.sh"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

FAILURES=0
CASES=0
# shellcheck disable=SC1091
. "$SCRIPT_DIR/../../tests/lib.sh"

extract_function prepare_attestation > "$WORK_DIR/harness.sh"
# shellcheck source=/dev/null
. "$WORK_DIR/harness.sh"

export CP_NODE=spiffe://strato.local/cp-node RUN_DIR="$WORK_DIR"

# Stands in for the server. FAIL_AT names the call at which it goes away.
server() {
  echo "$1 $2" >> "$WORK_DIR/calls"
  [ "$1 $2" != "$FAIL_AT" ] || return 1
  case "$1 $2" in
    "entry show") printf 'Entry ID         : old-1\nSPIFFE ID        : x\nEntry ID         : old-2\n' ;;
    "bundle show") echo current-ca ;;
    "token generate") echo "Token: new-token" ;;
  esac
}
prepare() { # <call that fails>
  FAIL_AT="$1" JOIN_TOKEN="" OLD_ENTRIES=""
  : > "$WORK_DIR/calls"
  if prepare_attestation; then echo ready; else echo "not ready"; fi > "$WORK_DIR/result"
}

for call in "entry show" "bundle show" "token generate"; do
  echo "prepare_attestation: the server goes away at '$call'"
  prepare "$call"
  check "the stored identity is used" "not ready" "$(cat "$WORK_DIR/result")"
  check "no token is reported" "" "$JOIN_TOKEN"
  check "the entries it needs are kept" 0 "$(grep -c delete "$WORK_DIR/calls")"
done

echo "prepare_attestation: the server answers"
prepare none
check "a new identity can be requested" ready "$(cat "$WORK_DIR/result")"
check "with the new token" new-token "$JOIN_TOKEN"
check "and the current bundle" current-ca "$(cat "$WORK_DIR/bundle.pem")"
check "the earlier entries are listed for removal" "old-1 old-2" "$(tr '\n' ' ' <<< "$OLD_ENTRIES" | sed 's/ $//')"

echo
if [ "$FAILURES" -gt 0 ]; then
  echo "agent-cp-entrypoint.sh: $FAILURES of $CASES checks FAILED"
  exit 1
fi
echo "agent-cp-entrypoint.sh: $CASES checks passed"
