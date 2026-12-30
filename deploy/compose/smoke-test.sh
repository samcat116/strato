#!/usr/bin/env bash
#
# Smoke test for the assembled deploy/compose stack, exercised THROUGH the
# nginx proxy. Some bugs only exist in the interaction between the control
# plane and a strict HTTP proxy — e.g. a duplicate Content-Length header
# (issue #517) passed every unit test and direct curl to the container, while
# nginx 502'd every agent image download. Only a composed stack can catch
# those, which is exactly what this script checks:
#
#   - /health through the proxy
#   - unauthenticated API requests are rejected
#   - image full download: 200, exactly one Content-Length == file size,
#     body checksum matches what was uploaded
#   - image ranged download: 206, exactly one Content-Length == range size,
#     Content-Range present (a "fix" that forced Content-Length to the full
#     file size would fail here)
#   - the agent mTLS listener (Envoy) presents a server certificate on :8443
#
# The image checks upload a small throwaway image into the given project and
# delete it afterwards.
#
# Usage:
#   ./smoke-test.sh [--context <name>] [--project <uuid>] [--agent-endpoint <host:port>]
#
# It tests the server of a strato CLI context (default: the current one) with
# that context's login, so run `strato login` first. --project defaults to the
# first project visible to that login. Exits non-zero if any check fails.
set -uo pipefail

cd "$(dirname "$0")" || { echo "cannot cd to $(dirname "$0")" >&2; exit 1; }

PROJECT_ID=""
AGENT_ENDPOINT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --context) export STRATO_CONTEXT="$2"; shift 2 ;;
    --project) PROJECT_ID="$2"; shift 2 ;;
    --agent-endpoint) AGENT_ENDPOINT="$2"; shift 2 ;;
    -h|--help)
      awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$(basename "$0")"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1 (see --help)" >&2
      exit 1
      ;;
  esac
done

# shellcheck source=lib/api.sh
. lib/api.sh
ORIGIN="$(context_server)"
ORIGIN="${ORIGIN%/}"

# Next to a deployment's .env, make sure that deployment is the one being tested.
if [[ -f .env ]]; then
  deployed="$(sed -n 's/^CONTROL_PLANE_URL=//p' .env)"
  if [[ -z "${STRATO_CONTEXT:-}" && -n "$ORIGIN" && -n "$deployed" && "${deployed%/}" != "$ORIGIN" ]]; then
    echo "Error: the current strato context points at $ORIGIN, but this deployment is $deployed." >&2
    echo "Pass --context to choose the one to test." >&2
    exit 1
  fi
  [[ -z "$AGENT_ENDPOINT" ]] && AGENT_ENDPOINT="$(sed -n 's/^EXTERNAL_HOSTNAME=//p' .env)"
fi
AGENT_ENDPOINT="${AGENT_ENDPOINT:-localhost:8443}"
require_login || exit 1

TMP="$(mktemp -d)"
IMAGE_ID=""

cleanup() {
  if [[ -n "$IMAGE_ID" && -n "$PROJECT_ID" ]]; then
    request DELETE "/api/projects/${PROJECT_ID}/images/${IMAGE_ID}" /dev/null >/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

PASS=0
FAIL=0
pass() { echo "  ok: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1" >&2; FAIL=$((FAIL + 1)); }

# expect_eq <label> <actual> <expected>
expect_eq() {
  if [[ "$2" == "$3" ]]; then
    pass "$1"
  else
    fail "$1 (got '$2', want '$3')"
  fi
}

# sha256 that works on both Linux (sha256sum) and macOS (shasum)
sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# download <headers-file> <body-file> [strato api options] — the status is the
# first line of the headers file. A failed status is for expect_eq to report.
download() {
  local headers="$1" body="$2"; shift 2
  strato_api "$DOWNLOAD" --include --file "$body" "$@" > "$headers" || true
}
status_of() { head -1 "$1" | cut -d' ' -f2; }
# header_value <headers-file> <header-name> — a header that was sent twice
# comes out as "a, b".
header_value() { grep -i "^$2:" "$1" | head -1 | cut -d' ' -f2-; }

echo "Smoke-testing ${ORIGIN} (agent endpoint ${AGENT_ENDPOINT})"

# --- 1. Health through the proxy ---------------------------------------------
code=$(curl -sS -o /dev/null -w '%{http_code}' "${ORIGIN}/health") || code="unreachable"
expect_eq "GET /health -> 200" "$code" "200"

# --- 2. Unauthenticated requests are rejected --------------------------------
code=$(curl -sS -o /dev/null -w '%{http_code}' "${ORIGIN}/api/projects")
if [[ "$code" == "401" || "$code" == "403" ]]; then
  pass "unauthenticated GET /api/projects -> $code"
else
  fail "unauthenticated GET /api/projects (got '$code', want 401/403)"
fi

# --- 3. Authenticated API access ---------------------------------------------
code=$(request GET /api/projects "$TMP/projects.json")
expect_eq "authenticated GET /api/projects -> 200" "$code" "200"

if [[ -z "$PROJECT_ID" && "$code" == "200" ]]; then
  PROJECT_ID=$(json_get "d[0]['id']" "$TMP/projects.json" 2>/dev/null || true)
fi
if [[ -z "$PROJECT_ID" ]]; then
  fail "no project available (pass --project); skipping image download checks"
else
  # --- 4. Upload a throwaway image artifact -----------------------------------
  BLOB_SIZE=1048576
  head -c "$BLOB_SIZE" /dev/urandom > "$TMP/smoke.raw"

  request POST "/api/projects/${PROJECT_ID}/images" "$TMP/image.json" \
    "{\"name\": \"smoke-test-$$\", \"description\": \"deploy/compose smoke test (safe to delete)\"}" >/dev/null
  IMAGE_ID=$(json_get "d['id']" "$TMP/image.json" 2>/dev/null || true)
  if [[ -z "$IMAGE_ID" ]]; then
    fail "create image shell"
  else
    pass "create image shell"
    code=$(strato_api "/api/projects/${PROJECT_ID}/images/${IMAGE_ID}/artifacts" \
      -F kind=disk-image -F "file=@$TMP/smoke.raw" --status --file /dev/null)
    expect_eq "upload ${BLOB_SIZE}-byte disk artifact -> 200" "$code" "200"

    DOWNLOAD="/api/projects/${PROJECT_ID}/images/${IMAGE_ID}/download?artifact=disk-image"

    # --- 5. Full download through the proxy -----------------------------------
    download "$TMP/h_full" "$TMP/out_full"
    expect_eq "full download -> 200" "$(status_of "$TMP/h_full")" "200"
    expect_eq "full download: one Content-Length == file size" "$(header_value "$TMP/h_full" Content-Length)" "$BLOB_SIZE"
    expect_eq "full download: body matches upload" "$(sha256 "$TMP/out_full")" "$(sha256 "$TMP/smoke.raw")"

    # --- 6. Ranged download (resumable agent fetches) -------------------------
    download "$TMP/h_range" "$TMP/out_range" -H 'Range: bytes=0-1023'
    expect_eq "ranged download -> 206" "$(status_of "$TMP/h_range")" "206"
    expect_eq "ranged download: one Content-Length == 1024" "$(header_value "$TMP/h_range" Content-Length)" "1024"
    if [[ "$(header_value "$TMP/h_range" Content-Range)" == "bytes 0-1023/${BLOB_SIZE}" ]]; then
      pass "ranged download: Content-Range correct"
    else
      fail "ranged download: Content-Range (got '$(header_value "$TMP/h_range" Content-Range)', want 'bytes 0-1023/${BLOB_SIZE}')"
    fi
    head -c 1024 "$TMP/smoke.raw" > "$TMP/blob_head"
    expect_eq "ranged download: bytes match" "$(sha256 "$TMP/out_range")" "$(sha256 "$TMP/blob_head")"

    # --- 7. Cleanup (also exercises DELETE through the proxy) -----------------
    code=$(request DELETE "/api/projects/${PROJECT_ID}/images/${IMAGE_ID}" /dev/null)
    if [[ "$code" == "200" || "$code" == "204" ]]; then
      pass "delete image -> $code"
      IMAGE_ID=""
    else
      fail "delete image (got '$code')"
    fi
  fi
fi

# --- 8. Agent mTLS listener (Envoy) ------------------------------------------
# A full agent handshake needs a SPIRE-issued client SVID, so settle for
# proving the TLS side is alive: Envoy must present a server certificate.
if command -v openssl >/dev/null 2>&1; then
  # Collected first, then matched. Piping straight into `grep -q` reported a
  # healthy listener as a failure: grep exits at the first match and closes the
  # pipe, openssl dies of SIGPIPE, and `set -o pipefail` promotes that to a
  # failed pipeline.
  cert_out=$(openssl s_client -connect "$AGENT_ENDPOINT" </dev/null 2>/dev/null)
  if [[ "$cert_out" == *"BEGIN CERTIFICATE"* ]]; then
    pass "Envoy mTLS listener presents a server certificate on ${AGENT_ENDPOINT}"
  else
    fail "Envoy mTLS listener on ${AGENT_ENDPOINT} (no server certificate presented)"
  fi
else
  echo "  skip: openssl not found, not checking the agent mTLS listener"
fi

echo
echo "${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
