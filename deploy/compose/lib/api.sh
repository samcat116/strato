#!/usr/bin/env bash
# Shared API helpers for the live Compose scripts and spawn-sim-fleet.sh.
#
# Requests go through `strato api`, so they carry the login of a CLI context
# instead of an API key. STRATO_CONTEXT names one; otherwise the current context
# applies. STRATO_CLI picks another CLI than the one built in this repository or
# the installed one.

if [[ -z "${STRATO_CLI:-}" ]]; then
  STRATO_CLI="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/cli/.build/debug/strato"
  [[ -x "$STRATO_CLI" ]] || STRATO_CLI=strato
fi

strato_api() { "$STRATO_CLI" api ${STRATO_CONTEXT:+--context "$STRATO_CONTEXT"} "$@"; }

# The server that the context points at.
context_server() {
  "$STRATO_CLI" context show ${STRATO_CONTEXT:+"$STRATO_CONTEXT"} | sed -n 's/^server: *//p'
}

# Fails with what to do unless the context is signed in.
require_login() {
  command -v "$STRATO_CLI" >/dev/null 2>&1 || {
    echo "Error: strato CLI not found. Install it, or run: swift build --package-path cli" >&2
    return 1
  }
  strato_api /api/projects --file /dev/null || {
    echo "Sign in first: strato login --server URL${STRATO_CONTEXT:+ --context $STRATO_CONTEXT}" >&2
    return 1
  }
}

# request METHOD PATH OUTPUT [JSON] -- prints only the HTTP status code.
request() {
  local method="$1" path="$2" output="$3" body="${4:-}"
  strato_api "$path" --method "$method" --status --file "$output" ${body:+--data "$body"}
}

json_get() {
  local expression="$1" file="$2"
  python3 -c "import json; d=json.load(open('$file')); print($expression)"
}

expect_code() {
  local label="$1" actual="$2" expected="$3" body_file="$4"
  if [[ "$actual" != "$expected" ]]; then
    echo "FAIL: $label returned $actual, expected $expected" >&2
    cat "$body_file" >&2
    exit 1
  fi
  echo "  ok: $label -> $actual"
}

wait_converged() {
  local vm_id="$1" generation="$2" label="$3" started=$SECONDS state
  while (( SECONDS - started < TIMEOUT_SECONDS )); do
    request GET "/api/vms/${vm_id}" "$TMP_DIR/state.json" >/dev/null
    state="$(python3 - "$generation" "$TMP_DIR/state.json" <<'PY'
import json, sys
target = int(sys.argv[1])
d = json.load(open(sys.argv[2]))
c = d["conditions"]
degraded = c.get("degraded")
if degraded and degraded.get("sinceGeneration") == target:
    print("failed:" + degraded.get("reason", "unknown error"))
elif c.get("converged") and c.get("observedGeneration", -1) >= target:
    print("done")
else:
    print("pending")
PY
)"
    case "$state" in
      done) echo "  ok: $label converged at generation $generation"; return ;;
      failed:*) echo "FAIL: $label ${state#failed:}" >&2; exit 1 ;;
    esac
    sleep 1
  done
  echo "FAIL: timed out waiting for $label at generation $generation" >&2
  cat "$TMP_DIR/state.json" >&2
  exit 1
}
