#!/usr/bin/env bash
# Starts the key service with a deployment's own config on an empty volume and
# checks that the control plane can sign in, create an organization's authority
# and have a certificate signed, and that it can do no more than that. Then
# restarts it, which has to unseal by itself.
#
#   bash deploy/compose/tests/key-service-test.sh [config directory] [image]
#
# Defaults to the Compose stack's config and image. Helm CI passes the chart's,
# together with the directory that holds its TLS files (TLS_DIR).

set -euo pipefail

compose_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
config="$(cd "${1:-$compose_dir/key-service}" && pwd)"
image="${2:-$(sed -n 's/^ *image: *\(openbao\/openbao:.*\)$/\1/p' "$compose_dir/docker-compose.yml")}"

work_dir="$(mktemp -d)"
server=""
cleanup() {
  [[ -z "$server" ]] || docker rm -f -v "$server" >/dev/null 2>&1 || true
  rm -rf "$work_dir"
}
trap cleanup EXIT
fail() {
  printf 'not ok: %s\n' "$1" >&2
  docker logs --tail 20 "$server" 2>&1 | cut -c1-400 >&2
  exit 1
}

scheme=http
tls=()
if [[ -n "${TLS_DIR:-}" ]]; then
  scheme=https
  tls=(-v "$(cd "$TLS_DIR" && pwd):/etc/key-service/tls:ro" -e BAO_CACERT=/etc/key-service/tls/ca.crt)
fi
server="$(docker run -d \
  -v "$config:/etc/key-service/config:ro" "${tls[@]}" -v /openbao/file \
  -e "KEY_SERVICE_UNSEAL_KEY=$(openssl rand -hex 32)" \
  -e KEY_SERVICE_SECRET=control-plane-secret \
  -e KEY_SERVICE_OPERATOR_PASSWORD=operator-password \
  -e "BAO_ADDR=$scheme://127.0.0.1:8200" \
  "$image" bao server -config=/etc/key-service/config)"

bao() { docker exec -i ${token:+-e "BAO_TOKEN=$token"} "$server" bao "$@"; }
wait_unsealed() {
  for _ in $(seq 60); do
    if bao status >/dev/null 2>&1; then return; fi
    sleep 0.5
  done
  fail "the key service did not start and unseal"
}
wait_unsealed

token=""
for _ in $(seq 20); do
  token="$(bao write -field=token auth/approle/login \
    role_id=control-plane secret_id=control-plane-secret 2>/dev/null)" && break
  sleep 0.5
done
[[ -n "$token" ]] || fail "the control plane could not sign in"

bao write guest-pki/issuers/generate/root/internal issuer_name=org-test key_name=org-test \
  key_type=ec key_bits=256 common_name=test ttl=87600h >/dev/null 2>&1 || fail "no authority was created"
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=ignored \
  -keyout /dev/null -out "$work_dir/csr.pem" 2>/dev/null
sign() {
  bao write -field=certificate guest-pki/issuer/org-test/sign/guest \
    csr=- uri_sans="$1" ttl=1h <"$work_dir/csr.pem"
}
sign spiffe://org-0123456789abcdef.strato.local/vm/1 >"$work_dir/leaf.pem" || fail "nothing was signed"
openssl x509 -in "$work_dir/leaf.pem" -noout -ext subjectAltName \
  | grep -q 'URI:spiffe://org-0123456789abcdef.strato.local/vm/1' || fail "the certificate has another name"

if sign spiffe://strato.local/control-plane >/dev/null 2>&1; then
  fail "it signed a name in the platform's trust domain"
fi
for refused in 'delete guest-pki/issuer/org-test' 'read guest-pki/roles/guest' 'read guest-pki/key/org-test'; do
  # shellcheck disable=SC2086 # split on purpose
  if bao $refused >/dev/null 2>&1; then fail "the control plane may run: $refused"; fi
done

docker restart "$server" >/dev/null
wait_unsealed
sign spiffe://org-0123456789abcdef.strato.local/vm/2 >/dev/null || fail "the authority did not survive a restart"

echo "key service: signs for organizations, refuses the rest, and unseals after a restart ($config)"
