#!/usr/bin/env bash
# Healthy when an agent could connect through this Envoy.
#
# "Envoy is running" is not enough. It reports itself live before SPIRE has
# given it a certificate, and it can sit in a network namespace that the control
# plane is not in. Both leave every agent offline while the web UI works.
#
# The image has no HTTP client, so this uses bash's /dev/tcp.
set -euo pipefail

ADMIN_PORT="${ENVOY_ADMIN_PORT:-9901}"
CONTROL_PLANE_PORT="${CONTROL_PLANE_PORT:-8080}"

fail() { echo "$*"; exit 1; }

# Prints the response to a GET, status line and headers included.
get() {
  local port="$1" path="$2"
  exec 3<>"/dev/tcp/127.0.0.1/$port" || return 1
  printf 'GET %s HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n' "$path" >&3
  cat <&3
  exec 3>&-
}

ready="$(get "$ADMIN_PORT" /ready 2>/dev/null)" || fail "Envoy's admin interface does not answer"
[[ "$ready" == "HTTP/1.1 200 "* ]] || fail "Envoy is not ready"

certs="$(get "$ADMIN_PORT" /certs 2>/dev/null)" || fail "Envoy's admin interface does not answer"
[[ "$certs" == *'/control-plane"'* ]] || fail "Envoy has no certificate from SPIRE yet"

live="$(get "$CONTROL_PLANE_PORT" /health/live 2>/dev/null)" || fail "Envoy cannot reach the control plane"
[[ "$live" == "HTTP/1.1 200 "* ]] || fail "The control plane does not answer Envoy"
