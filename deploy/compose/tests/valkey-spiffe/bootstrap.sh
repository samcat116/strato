#!/usr/bin/env bash
# Registers the two platform workloads and hands spire-agent-cp what
# ../../spiffe/agent-cp-entrypoint.sh expects.
set -euo pipefail

# Compose runs this again whenever it starts a dependent service.
[ ! -f /handoff/ready ] || exit 0

node=spiffe://strato.local/cp-node

spire-server entry create -parentID "$node" -selector unix:uid:101 \
  -spiffeID spiffe://strato.local/control-plane -x509SVIDTTL 40
spire-server entry create -parentID "$node" -selector unix:uid:10101 \
  -spiffeID spiffe://strato.local/valkey -x509SVIDTTL 40

spire-server token generate -spiffeID "$node" -ttl 600 | awk '/Token:/{printf "%s", $2}' \
  > /handoff/cp-agent-token
[ -s /handoff/cp-agent-token ]
spire-server bundle show -format pem > /handoff/bundle.pem
chown 10101:1000 /svid
touch /handoff/ready
