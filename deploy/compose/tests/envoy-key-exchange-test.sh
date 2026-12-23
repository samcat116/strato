#!/usr/bin/env bash
# Starts Envoy with a deployment's own config and checks, with real handshakes,
# that the agent listener negotiates hybrid post-quantum key exchange, still
# accepts classical clients, and reports both to Prometheus.
#
# Only the certificates are replaced: they normally come from SPIRE.
#
#   bash deploy/compose/tests/envoy-key-exchange-test.sh [envoy.yaml] [image]
#
# Defaults to the Compose stack's config and image. Helm CI passes the chart's.

set -euo pipefail

compose_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
config="${1:-$compose_dir/spiffe/envoy.yaml}"
image="${2:-$(sed -n 's/^ *image: *\(envoyproxy\/envoy:.*\)$/\1/p' "$compose_dir/docker-compose.yml")}"
# Ubuntu 24.04's own OpenSSL is 3.0; the hybrid group needs 3.5.
openssl_image=alpine/openssl:3.5.10

work_dir="$(mktemp -d)"
envoy=""
cleanup() {
  [[ -z "$envoy" ]] || docker rm -f "$envoy" >/dev/null 2>&1 || true
  rm -rf "$work_dir"
}
trap cleanup EXIT

fail() {
  printf 'not ok: %s\n' "$1" >&2
  [[ -z "$envoy" ]] || docker logs --tail 20 "$envoy" >&2
  exit 1
}

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
  -subj /CN=envoy-key-exchange-test \
  -addext 'subjectAltName=URI:spiffe://strato.local/agent/test' \
  -keyout "$work_dir/key.pem" -out "$work_dir/cert.pem" 2>/dev/null
# Envoy's image runs as its own user.
chmod 755 "$work_dir"
chmod 644 "$work_dir/key.pem"

python3 -c 'import yaml' 2>/dev/null || pip install --quiet pyyaml
ports="$(
  python3 - "$config" "$work_dir/envoy.yaml" <<'EOF'
import sys

import yaml

with open(sys.argv[1]) as source:
    config = yaml.safe_load(source)
listeners = {item["name"]: item for item in config["static_resources"]["listeners"]}
agent = listeners["agent_mtls_listener"]
tls = agent["filter_chains"][0]["transport_socket"]["typed_config"]["common_tls_context"]
del tls["tls_certificate_sds_secret_configs"]
del tls["validation_context_sds_secret_config"]
tls["tls_certificates"] = [
    {"certificate_chain": {"filename": "/test/cert.pem"}, "private_key": {"filename": "/test/key.pem"}}
]
tls["validation_context"] = {"trusted_ca": {"filename": "/test/cert.pem"}}
with open(sys.argv[2], "w") as output:
    yaml.safe_dump(config, output)
for name in ("agent_mtls_listener", "stats_listener"):
    print(listeners[name]["address"]["socket_address"]["port_value"])
EOF
)"
{ read -r agent_port; read -r stats_port; } <<<"$ports"

envoy="$(docker run -d -v "$work_dir:/test:ro" "$image" -c /test/envoy.yaml --log-level error)"

in_envoy_network() { # entrypoint, arguments...
  local entrypoint="$1"
  shift
  docker run --rm --network "container:$envoy" -v "$work_dir:/test:ro" \
    --entrypoint "$entrypoint" "$openssl_image" "$@" 2>&1
}
stats() { in_envoy_network wget -qO- "http://127.0.0.1:$stats_port$1"; }

started=""
for _ in $(seq 30); do
  if stats /stats/prometheus >/dev/null; then
    started=1
    break
  fi
  [[ "$(docker inspect -f '{{.State.Running}}' "$envoy")" == true ]] || fail 'Envoy did not start'
  sleep 1
done
[[ -n "$started" ]] || fail 'the stats listener never answered'

negotiated() { # s_client arguments...
  in_envoy_network openssl s_client -connect "127.0.0.1:$agent_port" \
    -cert /test/cert.pem -key /test/key.pem "$@" </dev/null || true
}
expect_group() { # name, expected line, s_client arguments...
  local name="$1" expected="$2" output
  shift 2
  output="$(negotiated "$@")"
  grep -qE "$expected" <<<"$output" || fail "$name: $output"
  printf 'ok: %s\n' "$name"
}
expect_group 'a client offering both gets the hybrid group' \
  'Negotiated TLS1.3 group: X25519MLKEM768' -groups X25519:X25519MLKEM768
expect_group 'a classical client still connects' \
  'Peer Temp Key: X25519,' -groups X25519

metrics="$(stats '/stats/prometheus?usedonly')"
for group in X25519MLKEM768 X25519; do
  grep -qE "^envoy_listener_ssl_curves\{.*envoy_ssl_curve=\"$group\".*\} 1$" <<<"$metrics" \
    || fail "no metric for the $group handshake"
done
printf 'ok: both key exchanges are counted for Prometheus\n'

for path in /config_dump /certs /stats; do
  if stats "$path" >/dev/null; then fail "the stats listener exposes $path"; fi
done
printf 'ok: the rest of the admin interface is not exposed\n'
