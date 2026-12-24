#!/usr/bin/env bash
# Runs the `dns` service of docker-compose.yml with a sample zone and asks it
# questions. Needs Docker on Linux, `dig`, and port 53
# free on 127.0.0.2.
#
#   bash deploy/compose/tests/outside-dns-test.sh
#
# The exporter that writes the zone files has its own tests in
# control-plane/Tests/AppNetworkTests/DNSZoneExportTests.swift.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
project="strato-outside-dns-test-$$"
server=127.0.0.2
client=127.0.0.7
stranger=127.0.0.8
secondary=127.0.0.3

export POSTGRES_PASSWORD=test VALKEY_PASSWORD=test CONTROL_PLANE_URL=http://localhost
export WEBAUTHN_RELYING_PARTY_ID=localhost WEBAUTHN_RELYING_PARTY_ORIGIN=http://localhost
export KEY_SERVICE_UNSEAL_KEY=test KEY_SERVICE_SECRET=test KEY_SERVICE_OPERATOR_PASSWORD=test
export DNS_LISTEN_ADDRESSES="" DNS_ALLOWED_CLIENTS="" DNS_TRANSFER_TO=""

compose() {
  docker compose -p "$project" --env-file /dev/null --profile dns \
    -f "$repo_root/deploy/compose/docker-compose.yml" "$@"
}

cleanup() { compose down --volumes >/dev/null 2>&1 || true; }
trap cleanup EXIT

fail() {
  echo "not ok: $1" >&2
  compose logs dns >&2 || true
  exit 1
}

# Starts `dns` with the current settings and waits for a line in its log.
start_expecting() {
  compose up -d dns >/dev/null 2>&1
  for _ in $(seq 20); do
    if compose logs dns 2>&1 | grep -qF -- "$1"; then return; fi
    sleep 0.5
  done
  fail "the dns service did not log '$1'"
}

# ask <source address> <dig arguments...>
ask() { dig +time=2 +tries=2 -b "$1" "@$server" "${@:2}"; }

if env -u COMPOSE_PROFILES docker compose --env-file /dev/null \
  -f "$repo_root/deploy/compose/docker-compose.yml" config --services | grep -q '^dns'; then
  fail "the dns services start without the dns profile"
fi

start_expecting DNS_LISTEN_ADDRESSES-is-not-set
export DNS_LISTEN_ADDRESSES="$server"
start_expecting DNS_ALLOWED_CLIENTS-is-not-set
export DNS_ALLOWED_CLIENTS="$client/32 192.0.2.0/24"
start_expecting "on $server"

docker run --rm -i --user 999:999 -v "${project}_dns_zones:/zones" alpine \
  sh -c 'cat > /zones/acme.internal.zone' <<'ZONE'
$ORIGIN acme.internal.
$TTL 60
@ IN SOA ns.acme.internal. hostmaster.acme.internal. 1 300 60 604800 30
@ IN NS ns.acme.internal.
web IN A 10.0.0.5
ZONE
sleep 2

[[ "$(ask "$client" +short web.acme.internal)" == 10.0.0.5 ]] || fail "an allowed client got no answer"
[[ "$(ask "$client" +short +tcp web.acme.internal)" == 10.0.0.5 ]] || fail "TCP got no answer"
ask "$client" missing.acme.internal | grep -q 'status: NXDOMAIN' || fail "a missing name is not NXDOMAIN"
ask "$client" example.com | grep -q 'status: REFUSED' || fail "a name outside the zones is not refused"
ask "$stranger" web.acme.internal | grep -q 'status: REFUSED' || fail "a client off the allowlist is not refused"
ask "$secondary" acme.internal AXFR | grep -q 'Transfer failed' || fail "zone transfers are on by default"

export DNS_TRANSFER_TO="$secondary"
start_expecting "Inserting zone"
sleep 2
ask "$secondary" acme.internal AXFR | grep -q '10.0.0.5' || fail "the secondary cannot copy the zone"
ask "$client" acme.internal AXFR | grep -q 'Transfer failed' || fail "any client can copy the zone"

echo 'docker-compose.yml: the dns service answers its allowlist and nobody else'
