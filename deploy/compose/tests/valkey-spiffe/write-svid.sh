#!/usr/bin/env bash
# Writes the current SVID, key and bundle to /svid. Each file is replaced by a
# rename. Valkey checks that the certificate and key match before it loads
# them, and keeps the old pair if a reload lands between two renames.
set -uo pipefail
umask 027
staging=/svid/.staging
mkdir -p "$staging"

while true; do
  if spire-agent api fetch x509 -silent -socketPath /run/spire/agent/sockets/workload.sock \
      -write "$staging" >/dev/null; then
    chmod 0640 "$staging"/*
    if ! cmp -s "$staging/svid.0.pem" /svid/svid.pem || ! cmp -s "$staging/bundle.0.pem" /svid/bundle.pem; then
      mv "$staging/bundle.0.pem" /svid/bundle.pem
      mv "$staging/svid.0.key" /svid/svid.key
      mv "$staging/svid.0.pem" /svid/svid.pem
    fi
  fi
  sleep 2
done
