#!/usr/bin/env bash
# Test matrix for ADR 0013 against real SPIRE, Envoy and Valkey. Takes about
# three minutes, most of it waiting for certificates and the CA to rotate.
# Needs Docker. Leaves nothing behind; set KEEP=1 to keep the lab running.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1

# Always name the lab's own file and project. A COMPOSE_FILE or
# COMPOSE_PROJECT_NAME left in the caller's environment would otherwise point
# `down -v` at a real deployment's volumes.
compose() {
  docker compose --project-name strato-valkey-spiffe-lab --file "$PWD/docker-compose.yml" "$@"
}

failures=0
note() { printf 'note    %s: %s\n' "$1" "$2"; }
ok() { printf 'ok      %s\n' "$1"; }
bad() { printf 'NOT OK  %s\n        got: %s\n' "$1" "$2"; failures=$((failures + 1)); }
expect() { # name, extended regex, actual
  if grep -qE -- "$2" <<<"$3"; then ok "$1"; else bad "$1" "$3"; fi
}
cleanup() { [ -n "${KEEP:-}" ] || compose down -v -t 1 >/dev/null 2>&1; }
trap cleanup EXIT

# Every probe has its own deadline, so a stalled connection fails its check.
in_client() { compose exec -T client timeout 10 "$@" 2>&1; }
via_envoy() { in_client valkey-cli -h 127.0.0.1 -p 6380 "$@"; }
# direct <certificate directory> <command...>: dial Valkey without Envoy.
direct() {
  local dir=/certs/$1; shift
  in_client valkey-cli -h valkey -p 6390 --tls --cacert /certs/other/bundle.pem \
    --cert "$dir/svid.pem" --key "$dir/key.pem" "$@"
}
# mint <directory> <SPIFFE ID> <ttl>: a genuine certificate from the platform CA.
mint() {
  compose exec -T spire-server sh -c \
    "rm -rf /tmp/m && mkdir /tmp/m && spire-server x509 mint -spiffeID $2 -ttl $3 -write /tmp/m >/dev/null && tar -C /tmp/m -c ." |
    in_client sh -c "mkdir -p /certs/$1 && tar -C /certs/$1 -x"
}
# forge <directory> <SPIFFE ID>: the same shape of certificate from another CA.
forge() {
  in_client sh -c "mkdir -p /certs/$1 && cd /certs/$1 &&
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
      -subj /O=other -keyout ca.key -out ca.pem &&
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /O=other -keyout key.pem -out csr.pem &&
    printf 'subjectAltName=URI:%s\nextendedKeyUsage=clientAuth\n' '$2' > ext &&
    openssl x509 -req -in csr.pem -CA ca.pem -CAkey ca.key -CAcreateserial -days 1 -extfile ext -out svid.pem" >/dev/null
}
envoy_serial() { # of the client certificate Envoy presents
  in_client wget -qO- http://127.0.0.1:9901/certs | jq -r '[.certificates[].cert_chain[].serial_number] | unique | join(",")'
}
wait_for() { # seconds, command...
  local deadline=$((SECONDS + $1)); shift
  until "$@"; do [ $SECONDS -lt $deadline ] || return 1; sleep 1; done
}

compose down -v -t 1 >/dev/null 2>&1
compose up -d --quiet-pull >/dev/null 2>&1 || { compose logs --tail 20; exit 1; }
mint other spiffe://strato.local/some-other-workload 10m
mint expiring spiffe://strato.local/control-plane 5s
forge wrong-domain spiffe://org-0123456789abcdef.strato.local/control-plane
forge forged spiffe://strato.local/control-plane
expiring_since=$SECONDS
connected() { [ "$(via_envoy PING)" = PONG ]; }
wait_for 30 connected || { compose logs --tail 20 envoy valkey; exit 1; }

echo '# Authorized caller'
expect 'control plane is logged in as its SPIFFE ID' '^spiffe://strato.local/control-plane$' "$(via_envoy ACL WHOAMI)"
expect 'it can use the data commands it needs' '^OK$' "$(via_envoy SET lab:key 1)"
expect 'it cannot reconfigure Valkey' '^NOPERM' "$(via_envoy CONFIG GET port)"
expect 'it cannot erase all data' '^NOPERM' "$(via_envoy FLUSHALL)"
expect 'the key exchange is hybrid post-quantum' 'ssl.curves.X25519MLKEM768: [1-9]' \
  "$(in_client wget -qO- 'http://127.0.0.1:9901/stats?filter=cluster.valkey.ssl.curves')"

echo '# Rejected callers'
expect 'no certificate' 'certificate required|closed|reset|EOF' \
  "$(in_client valkey-cli -h valkey -p 6390 --tls --cacert /certs/other/bundle.pem PING)"
expect 'platform CA, wrong SPIFFE ID: connects, but is not logged in' '^NOAUTH' "$(direct other GET lab:key)"
expect 'other trust domain' 'unknown ca|closed|reset' "$(direct wrong-domain PING)"
expect 'control-plane SPIFFE ID signed by another CA' 'unknown ca|closed|reset' "$(direct forged PING)"
# SPIRE backdates and rounds, so give the 5s certificate 15s to lapse.
while [ $((SECONDS - expiring_since)) -lt 15 ]; do sleep 1; done
expect 'control-plane SPIFFE ID, expired' 'certificate expired|closed|reset' "$(direct expiring PING)"

echo '# Rejected server'
expect 'Envoy refuses a platform workload that is not Valkey' 'closed|reset' \
  "$(in_client valkey-cli -h 127.0.0.1 -p 6381 PING)"
expect 'and the reason is the SAN check' ': [1-9]' \
  "$(in_client wget -qO- 'http://127.0.0.1:9901/stats?filter=cluster.impostor.ssl.fail_verify_san')"
expect 'control: that server works for a client that does not pin' '^PONG$' \
  "$(in_client valkey-cli -h impostor -p 6390 --tls --insecure --cert /certs/other/svid.pem --key /certs/other/key.pem PING)"

echo '# Compatibility'
expect 'password listener still accepts the password' '^PONG$' \
  "$(in_client valkey-cli -h valkey -p 6379 --no-auth-warning -a lab-password PING)"
expect 'password listener still refuses callers without it' '^NOAUTH' "$(in_client valkey-cli -h valkey -p 6379 PING)"

# Not checks: these record what Valkey does when the contract is set up wrong.
echo '# Observed misconfigurations (see the ADR)'
note 'unknown SPIFFE ID on a server with no default password is logged in as' \
  "$(in_client valkey-cli -h impostor -p 6390 --tls --insecure --cert /certs/other/svid.pem --key /certs/other/key.pem ACL WHOAMI)"
note 'control plane that also sends the password is logged in as' \
  "$(via_envoy --no-auth-warning -a lab-password ACL WHOAMI)"

# One connection held open from here to the end. Both logs carry the time of
# every reply, so a stall shows up as a gap.
compose exec -d client sh -c \
  '(while :; do echo "CLIENT ID"; sleep 1; done) | valkey-cli -h 127.0.0.1 -p 6380 2>&1 |
     while read -r line; do echo "$(date +%s) $line"; done > /tmp/held.log'
held_ids() { in_client cut -d ' ' -f 2- /tmp/held.log | sort -u | tr '\n' ' ' | sed 's/ $//'; }
# longest_gap <log> <since>: seconds without a reply, up to now.
longest_gap() {
  in_client cat "$1" | awk -v last="$2" -v now="$(date +%s)" \
    '$1 >= last { if ($1 - last > gap) gap = $1 - last; last = $1 } END { if (now - last > gap) gap = now - last; print gap + 0 }'
}

echo '# SPIRE agent outage'
compose stop -t 1 spire-agent-cp >/dev/null 2>&1
stopped_at=$(date +%s)
envoy_expiry=$(in_client wget -qO- http://127.0.0.1:9901/certs |
  jq -r '[.certificates[].cert_chain[].expiration_time | fromdate] | min')
# jq parses the date because BSD date has no -d.
valkey_expiry=$(compose exec -T valkey-svid cat /svid/svid.pem | openssl x509 -noout -enddate |
  jq -Rr 'ltrimstr("notAfter=") | rtrimstr(" GMT") | strptime("%b %d %H:%M:%S %Y") | mktime')
for expiry in "$envoy_expiry" "$valkey_expiry"; do
  case $expiry in '' | *[!0-9]*) echo "could not read a certificate's expiry" >&2; exit 1 ;; esac
done
first_expiry=$((envoy_expiry < valkey_expiry ? envoy_expiry : valkey_expiry))
last_expiry=$((envoy_expiry > valkey_expiry ? envoy_expiry : valkey_expiry))
disconnected() { ! connected; }
if wait_for 90 disconnected; then
  failed_at=$(date +%s)
  if [ "$failed_at" -ge "$first_expiry" ]; then
    ok "new connections work until a certificate expires ($((first_expiry - stopped_at))s after the stop), then fail"
  else
    bad 'new connections work until a certificate expires' "failed $((first_expiry - failed_at))s early"
  fi
else
  bad 'new connections fail once certificates expire' 'still connecting'
fi
while [ "$(date +%s)" -lt $((last_expiry + 3)) ]; do sleep 1; done
expect 'the held connection still answers after both certificates expired' '^[0-3]$' "$(longest_gap /tmp/held.log "$stopped_at")"
compose start spire-agent-cp >/dev/null 2>&1
if wait_for 60 connected; then ok 'new connections recover with the agent'; else bad 'new connections recover with the agent' "$(via_envoy PING)"; fi

echo '# Rotation (a new connection every 0.5s, and the held one)'
compose exec -d client sh -c \
  'while :; do echo "$(date +%s) $(timeout 5 valkey-cli -h 127.0.0.1 -p 6380 PING 2>&1)" >> /tmp/new.log; sleep 0.5; done'
rotation_started=$(date +%s)
leaf=$(envoy_serial)
leaf_rotated() { [ "$(envoy_serial)" != "$leaf" ]; }
issuer() { # key id of the CA that signed Valkey's current certificate
  compose exec -T valkey-svid cat /svid/svid.pem | openssl x509 -noout -ext authorityKeyIdentifier | tail -1
}
first_issuer=$(issuer)
new_ca_signs() { local now; now=$(issuer); [ -n "$now" ] && [ "$now" != "$first_issuer" ]; }
if wait_for 60 leaf_rotated; then ok "client certificate rotated"; else bad "client certificate rotated" "$leaf"; fi
if wait_for 150 new_ca_signs; then ok "Valkey's certificate is signed by the new CA"; else bad "Valkey's certificate is signed by the new CA" timeout; fi
sleep 45 # one more full certificate lifetime, so no old-CA certificate is left
new_ok=$(in_client grep -c PONG /tmp/new.log); new_bad=$(in_client grep -vc PONG /tmp/new.log)
expect "no new connection failed ($new_ok made)" '^0$' "$new_bad"
expect 'new connections never stalled' '^[0-3]$' "$(longest_gap /tmp/new.log "$rotation_started")"
expect 'the held connection never dropped' '^[0-9]+$' "$(held_ids)"
expect 'the held connection never stalled' '^[0-3]$' "$(longest_gap /tmp/held.log "$rotation_started")"

echo '# Revocation'
compose exec -T valkey valkey-cli --no-auth-warning -a lab-password \
  ACL DELUSER spiffe://strato.local/control-plane >/dev/null
expect 'deleting the ACL user logs out new connections' '^NOAUTH' "$(via_envoy GET lab:key)"
dropped() { [ "$(held_ids | wc -w)" -gt 1 ]; }
if wait_for 10 dropped; then ok 'and closes the held one'; else bad 'and closes the held one' 'still open'; fi

echo
if [ "$failures" -eq 0 ]; then echo 'All checks passed.'; else echo "$failures check(s) failed."; exit 1; fi
