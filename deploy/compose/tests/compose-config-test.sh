#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
compose_file="$repo_root/deploy/compose/docker-compose.yml"

render_public_address() {
  local -a environment=(env -u SPIRE_SERVER_PUBLIC_ADDRESS)
  if [[ $# -eq 1 ]]; then
    environment=(env "SPIRE_SERVER_PUBLIC_ADDRESS=$1")
  fi

  "${environment[@]}" \
    "${common_env[@]}" \
    STRATO_HOSTNAME=strato.example.test \
    SPIRE_NODE_PORT=18085 \
    docker compose -f "$compose_file" config --format json \
    | jq -er '.services["control-plane"].environment.SPIRE_SERVER_PUBLIC_ADDRESS'
}

common_env=(
  POSTGRES_PASSWORD=test
  VALKEY_PASSWORD=test
  WEBAUTHN_RELYING_PARTY_ID=strato.example.test
  WEBAUTHN_RELYING_PARTY_ORIGIN=https://strato.example.test
  CONTROL_PLANE_URL=https://strato.example.test
  KEY_SERVICE_UNSEAL_KEY=test
  KEY_SERVICE_SECRET=test
  KEY_SERVICE_OPERATOR_PASSWORD=test
)

legacy_address="$(render_public_address 2>/dev/null)"

if [[ "$legacy_address" != "strato.example.test:18085" ]]; then
  printf 'not ok: legacy environment rendered SPIRE address %q\n' "$legacy_address" >&2
  exit 1
fi

explicit_address="$(render_public_address spire.example.test:28085 2>/dev/null)"

if [[ "$explicit_address" != "spire.example.test:28085" ]]; then
  printf 'not ok: explicit SPIRE address rendered as %q\n' "$explicit_address" >&2
  exit 1
fi

echo 'docker-compose.yml: legacy and explicit SPIRE public addresses render correctly'

config="$(env "${common_env[@]}" docker compose -f "$compose_file" config --format json 2>/dev/null)"

# A container that owns the namespace others join must never restart by itself:
# Docker gives it a new one, and the others stay in the old one.
for service in control-plane envoy spire-api-bridge; do
  mode="$(jq -r --arg service "$service" '.services[$service].network_mode' <<<"$config")"
  if [[ "$mode" != "service:control-plane-netns" ]]; then
    printf 'not ok: %s has network_mode %q\n' "$service" "$mode" >&2
    exit 1
  fi
done

jq -e '.services["control-plane-netns"]
  | (.networks.default.aliases | index("control-plane")) != null
    and ([.ports[].target] == [8443])
    and .command == ["sleep", "infinity"]' <<<"$config" >/dev/null \
  || { echo 'not ok: control-plane-netns must answer to control-plane, publish 8443 and only sleep' >&2; exit 1; }

echo 'docker-compose.yml: control-plane, envoy and spire-api-bridge share a namespace that outlives them'

unchecked="$(jq -r '.services | to_entries[]
  | select(.value.restart == "unless-stopped" and .value.healthcheck == null) | .key' <<<"$config")"
if [[ "$unchecked" != "control-plane-netns" ]]; then
  printf 'not ok: long-running services without a health check: %s\n' "${unchecked//$'\n'/ }" >&2
  exit 1
fi

echo 'docker-compose.yml: every other long-running service has a health check'
