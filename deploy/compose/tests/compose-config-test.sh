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

org_env="$(mktemp)"
trap 'rm -f "$org_env"' EXIT
check_default_organization() {
  local expected="$1"
  shift
  env -u DEFAULT_ORGANIZATION_ID "${common_env[@]}" "$@" \
    docker compose --env-file "$org_env" -f "$compose_file" config --format json 2>/dev/null \
    | jq -e --arg expected "$expected" '
        .services["control-plane"].environment.DEFAULT_ORGANIZATION_ID
        == (if $expected == "" then null else $expected end)' >/dev/null \
    || { echo "not ok: unexpected DEFAULT_ORGANIZATION_ID for $expected" >&2; exit 1; }
}

check_default_organization ""
file_id=1f2dacf3-9353-4bee-aca3-d21412636eb4
printf 'DEFAULT_ORGANIZATION_ID=%s\n' "$file_id" >"$org_env"
check_default_organization "$file_id"
shell_id=2c968699-aaac-4a65-b9c2-872540ef655b
check_default_organization "$shell_id" "DEFAULT_ORGANIZATION_ID=$shell_id"
echo 'docker-compose.yml: default organization is optional and honors .env and shell overrides'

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

# SPIRE supports agents that are no newer than their server, and the installer and
# the chart follow this deployment's version.
spire_pins() {
  case "$1" in
    compose)
      jq -r '.services[] | select(.build.args.SPIRE_VERSION) | .build.args.SPIRE_VERSION, (.image | sub(".*:"; ""))' \
        <<<"$config"
      ;;
    installer) sed -n 's/^SPIRE_VERSION="\(.*\)"/\1/p' "$repo_root/deploy/agent/install.sh" ;;
    chart)
      grep -A1 'repository: ghcr.io/spiffe/spire-server' "$repo_root/deploy/helm/strato-control-plane/values.yaml" \
        | sed -n 's/.*tag: "\(.*\)"/\1/p'
      ;;
    tests) grep -rhoE 'SPIRE_VERSION:-[0-9.]+' "$repo_root/deploy/compose" | sed 's/.*:-//' ;;
  esac
}
spire_version=
for source in compose installer chart tests; do
  # A source without a version means that this check no longer finds the pin.
  pins="$(spire_pins "$source" | sort -u)"
  spire_version="${spire_version:-$pins}"
  if [[ -z "$pins" || "$pins" != "$spire_version" || "$pins" == *$'\n'* ]]; then
    printf 'not ok: SPIRE pin in %s: "%s", expected "%s"\n' "$source" "$pins" "$spire_version" >&2
    exit 1
  fi
done

echo 'docker-compose.yml: the server, the installer and the chart pin the same SPIRE version'

# update.sh takes older servers through these, one minor version at a time.
step_before=
for step in $(sed -n 's/^SPIRE_STEPS="\(.*\)"/\1/p' "$repo_root/deploy/compose/update.sh"); do
  minor="$(cut -d. -f2 <<<"$step")"
  if [[ -n "$step_before" && "$minor" -ne $((step_before + 1)) ]]; then
    printf 'not ok: SPIRE_STEPS in update.sh skips a version before %s\n' "$step" >&2
    exit 1
  fi
  step_before="$minor"
done
if [[ "${step:-}" != "$spire_version" ]]; then
  printf 'not ok: SPIRE_STEPS in update.sh ends with "%s", expected "%s"\n' "${step:-}" "$spire_version" >&2
  exit 1
fi

echo 'update.sh: takes SPIRE to the pinned version without skipping one'

# SPIRE writes the issuer into tokens, and the control plane serves the keys there.
issuers="$(jq -r '.services["spire-server", "control-plane"].environment.SPIFFE_JWT_ISSUER' <<<"$config" | sort -u)"
if [[ "$issuers" != "https://strato.example.test/api/public/identity" ]]; then
  printf 'not ok: SPIRE and the control plane have the issuers "%s"\n' "$issuers" >&2
  exit 1
fi

echo 'docker-compose.yml: SPIRE and the control plane have the same token issuer'
