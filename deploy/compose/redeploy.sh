#!/usr/bin/env bash
#
# Redeploy services of the Strato compose stack.
#
# Pulls (or builds) the images, stops the old control plane before starting the
# new one, and leaves everything else running. control-plane, envoy,
# spire-api-bridge and key-service share the network namespace of control-plane-netns, so agents
# reconnect through the same Envoy once the new control plane is up.
#
# Usage:
#   ./redeploy.sh                  # pull + redeploy control-plane
#   ./redeploy.sh frontend         # pull + redeploy the frontend
#   ./redeploy.sh all              # both
#   ./redeploy.sh --build [...]    # build from source instead of pulling
#                                  # (requires the build: override, see README)
#   ./redeploy.sh --no-pull [...]  # skip pull/build; redeploy the image
#                                  # already present locally
set -euo pipefail

cd "$(dirname "$0")"

MODE="pull"
TARGET="control-plane"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --build) MODE="build"; shift ;;
    --no-pull) MODE="none"; shift ;;
    control-plane|frontend|all) TARGET="$1"; shift ;;
    -h|--help)
      sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown argument: $1 (see --help)" >&2
      exit 1
      ;;
  esac
done

case "$TARGET" in
  all) SERVICES=(control-plane frontend) ;;
  *) SERVICES=("$TARGET") ;;
esac

case "$MODE" in
  pull) docker compose pull "${SERVICES[@]}" ;;
  build) docker compose build "${SERVICES[@]}" ;;
  none) ;;
esac

docker compose up -d --force-recreate "${SERVICES[@]}"

# Recreates these only if their own configuration changed. That includes a
# stack from before control-plane-netns existed, where they still sit in the
# old control-plane container's namespace.
if [[ "$TARGET" != frontend ]]; then
  docker compose up -d spire-api-bridge envoy key-service
fi

# The proxy re-resolves upstream IPs via Docker's embedded DNS (nginx.conf
# uses a request-time resolver), so it converges on the new containers within
# ~10s on its own. Restart it anyway: it is instant, drops nothing important,
# and also covers a proxy still running a pre-resolver nginx.conf.
docker compose restart proxy

echo
echo "Redeployed: ${SERVICES[*]}"
docker compose ps "${SERVICES[@]}"
