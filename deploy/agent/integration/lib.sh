# shellcheck shell=bash
# What the installer scenarios beside this file share: a new control plane, hosts
# with systemd, and what "healthy" means. Sourcing it starts the control plane.
#
# The scenarios mutate root-owned state in disposable containers. They may run only
# on a GitHub-hosted Linux VM, never on a developer or self-hosted runner.
set -euo pipefail

[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted &&
    "${RUNNER_OS:-}" == Linux ]] || {
  echo 'Installer integration requires an ephemeral GitHub-hosted Linux runner.' >&2
  exit 1
}
release="${INSTALLER_TEST_RELEASE:?published release required}"
[[ "$release" =~ ^main-[0-9a-f]{12}$ ]] || exit 1
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
work="$(mktemp -d "${RUNNER_TEMP:?}/strato-installer.XXXXXX")"
project="strato-installer-${GITHUB_RUN_ID:?}-${GITHUB_RUN_ATTEMPT:?}"
image="$project-systemd"
network="${project}_default"
# What cleanup removes besides the Compose project.
hosts=()
containers=() # Without systemd.
images=()
compose=(docker compose -p "$project" -f "$work/compose/docker-compose.yml" -f "$work/compose/installer-ci.yml")

cleanup() {
  local rc=$? host
  # Service state and bounded logs aid debugging; never print the root-only
  # bootstrap cache, SPIRE key/token files, or generated .env.
  if (( rc != 0 )); then
    "${compose[@]}" ps -a || true
    for host in "${hosts[@]}"; do
      if docker inspect "$host" >/dev/null 2>&1; then
        echo "--- $host"
        docker exec "$host" systemctl --failed --no-pager || true
        docker exec "$host" journalctl --no-pager -n 100 -u strato-agent.service \
          -u spire-agent.service -u spiffe-helper.service -u strato-alloy.service -u alloy.service || true
      fi
    done
    for host in "${containers[@]}"; do
      echo "--- $host"
      docker logs --tail 50 "$host" || true
    done
  fi
  docker rm -f "${hosts[@]}" "${containers[@]}" >/dev/null 2>&1 || true
  "${compose[@]}" down --volumes --remove-orphans >/dev/null 2>&1 || true
  docker image rm "${images[@]}" >/dev/null 2>&1 || true
  rm -rf -- "$work"
  return "$rc"
}
trap cleanup EXIT

# Copy a new Compose configuration into an exclusive temporary project. Only
# the test network may access the control plane; do not publish host ports,
# and don't start the frontend or nginx (we only need the API).
cp -R "$repo/deploy/compose" "$work/compose"
rm -f "$work/compose/.env" "$work/compose/docker-compose.override.yml"
bash "$work/compose/setup.sh"
cat > "$work/compose/installer-ci.yml" <<'YAML'
services:
  spire-server:
    ports: !reset []
  control-plane-netns:
    ports: !reset []
YAML
export STRATO_VERSION="$release"
export STRATO_HOSTNAME=control-plane
export EXTERNAL_HOSTNAME=control-plane:8443
export SPIRE_SERVER_PUBLIC_ADDRESS=spire-server:8085

"${compose[@]}" up -d --wait --wait-timeout 420 \
  control-plane envoy spire-api-bridge spire-bundle-refresher key-service

# Bootstrap seeds an administrator who still has to register a passkey, and no
# browser runs here. The database is disposable, so write that person's CLI login
# into it: one hour, longer than this job may run. Mask it before it can appear
# in logs.
"${compose[@]}" run --rm -T bootstrap bootstrap --env production \
  --admin-email installer@example.com --username installer >/dev/null
access_token="st_$(openssl rand -hex 32)"
printf '::add-mask::%s\n' "$access_token"
"${compose[@]}" exec -T db psql -qX -v ON_ERROR_STOP=1 -U vapor_username -d vapor_database <<SQL
INSERT INTO cli_sessions (id, user_id, client_name, restriction_actions, access_token_hash,
    access_token_prefix, access_token_expires_at, refresh_token_hash, refresh_token_expires_at)
SELECT gen_random_uuid(), id, 'installer fixture', '{*}',
    '$(printf %s "$access_token" | sha256sum | cut -d' ' -f1)', 'st_fixture', now() + interval '1 hour',
    '$(openssl rand -hex 32)', now() + interval '1 hour'
FROM users WHERE username = 'installer';
SQL
api() {
  local method="$1" path="$2" body="${3:-}"
  local args=(-fsS --max-time 30 -X "$method" -H "Authorization: Bearer $access_token")
  [[ -z "$body" ]] || args+=(-H 'Content-Type: application/json' -d "$body")
  "${compose[@]}" exec -T control-plane curl "${args[@]}" "http://localhost:8080$path"
}

org="$(api GET /api/organizations | jq -er '(if type == "array" then . else .items end)[0].id')"
site="$(api GET /api/sites | jq -er '.items[0].id')"
enroll() {
  local agent_name="$1" fixture_token
  fixture_token="$(api POST /api/agent-enrollments "$(jq -nc --arg name "$agent_name" --arg org "$org" --arg site "$site" \
    '{agentName:$name,organizationId:$org,siteId:$site,expirationHours:1}')" | jq -er '.bootstrapToken')"
  [[ "$fixture_token" == enroll_v1_* ]] || return 1
  printf '::add-mask::%s\n' "$fixture_token" >&2
  printf '%s\n' "$fixture_token"
}

build_image() { # <tag> <docker build arguments...>
  images+=("$1")
  docker build -t "$@"
}
build_image "$image" "$repo/deploy/agent/integration"

boot_host() {
  local name="$1" host_image="${2:-$image}"
  hosts+=("$name")
  # Privilege permits systemd and libvirt on the ephemeral VM. Private cgroup
  # and network namespaces, no host filesystem/socket mounts, no host KVM or
  # GPU devices passed explicitly; do not create any guest. Test host is not
  # a deployment target.
  # The installer executes the verified downloaded agent in mktemp's
  # directory before installing it; Docker tmpfs defaults to noexec.
  docker run -d --name "$name" --hostname "$name" --network "$network" \
    --privileged --cgroupns private --tmpfs /run --tmpfs /run/lock \
    --tmpfs /tmp:rw,exec,nosuid,nodev,mode=1777 "$host_image" >/dev/null
  local _attempt
  for _attempt in $(seq 1 60); do
    if docker exec "$name" systemctl is-active --quiet multi-user.target 2>/dev/null; then break; fi
    sleep 1
  done
  docker exec "$name" systemctl is-active --quiet multi-user.target
  # docker cp does not copy into a container's tmpfs mounts. Use a regular
  # path readable by the unprivileged refusal case, not /tmp.
  docker cp "$repo/deploy/agent/install.sh" "$name:/usr/local/share/installer-under-test.sh"
  docker exec "$name" chmod 0755 /usr/local/share/installer-under-test.sh
  # In the real installer, HTTP bootstrap is permitted only via loopback.
  # Route that loopback endpoint to this job's same-network control plane.
  docker exec "$name" systemd-run --quiet --unit=installer-test-api /usr/bin/socat \
    TCP-LISTEN:18080,bind=127.0.0.1,reuseaddr,fork TCP:control-plane:8080
  for _attempt in $(seq 1 30); do
    if docker exec "$name" curl -fsS --max-time 3 http://127.0.0.1:18080/health/ready >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  echo "Fixture API is not reachable from $name" >&2
  return 1
}

# install_on <host> <uid> <version> <token> [installer], with the options in
# `options`.
options=()
install_on() {
  local name="$1" uid="$2" version="$3" enrollment="$4"
  local installer="${5:-/usr/local/share/installer-under-test.sh}"
  docker exec --user "$uid" "$name" bash "$installer" \
    --enrollment-token "$enrollment" \
    --enrollment-api-url http://127.0.0.1:18080/api/agent-enrollments/bootstrap \
    --version "$version" "${options[@]}"
}

# Looks for $release, unless a caller sets agent_version. Agents of v* releases
# report their version without the v.
agent_online() {
  local agent_name="$1" version="${agent_version:-$release}"
  api GET /api/agents | jq -er --arg name "$agent_name" --arg version "${version#v}" '
    .items[] | select(.name == $name and .status == "online" and (.version | ltrimstr("v")) == $version)
    | select(.lastHeartbeat != null)
    | [.id, .lastHeartbeat] | @tsv'
}

services_healthy() {
  local host="$1" alloy_service="$2" cert_dir="$3" unit
  for unit in spire-agent strato-agent spiffe-helper "$alloy_service"; do
    docker exec "$host" systemctl is-active --quiet "$unit.service" || return 1
  done
  docker exec "$host" /usr/local/bin/spire-agent healthcheck \
    -socketPath /var/run/spire/sockets/workload.sock >/dev/null 2>&1 &&
  docker exec "$host" test -s "$cert_dir/svid.pem"
}

# After a restart: the epoch from which on only the new process can have reported.
# The old one may have done so in this very second.
after_restart() { echo $(( $(date +%s) + 1 )); }

# wait_healthy <host> <agent> <epoch of the oldest heartbeat that counts>
#   [Alloy's service] [its certificates]: prints the agent's id
wait_healthy() {
  local host="$1" agent_name="$2" not_before="$3"
  local alloy_service="${4:-strato-alloy}" cert_dir="${5:-/var/lib/strato/alloy/certs}"
  local _attempt entry id heartbeat heartbeat_epoch
  for _attempt in $(seq 1 90); do
    if entry="$(agent_online "$agent_name" 2>/dev/null)" && [[ -n "$entry" ]] &&
       read -r id heartbeat <<<"$entry" &&
       heartbeat_epoch="$(date -d "$heartbeat" +%s)" &&
       [[ "$heartbeat_epoch" -ge "$not_before" ]] &&
       services_healthy "$host" "$alloy_service" "$cert_dir"; then
      printf '%s\n' "$id"
      return 0
    fi
    sleep 2
  done
  echo "$agent_name never sent a fresh heartbeat at the expected version with running companion services" >&2
  return 1
}
