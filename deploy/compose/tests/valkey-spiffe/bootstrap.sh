#!/usr/bin/env bash
# Registers the two platform workloads and hands spire-agent-cp what
# ../../spiffe/agent-cp-entrypoint.sh expects.
#
# This is not ../../spiffe/bootstrap.sh on purpose. The lab needs 40 second
# certificates and an entry for Valkey, which the deployment does not have yet,
# and it always starts empty, so it has no entries to update. The control-plane
# entry keeps the deployment's SPIFFE ID, parent and selector.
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
