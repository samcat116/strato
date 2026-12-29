#!/usr/bin/env bash
# This test mutates root-owned state in disposable containers. It may run only
# on a GitHub-hosted Linux VM, never on a developer or self-hosted runner.
set -euo pipefail

[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted &&
    "${RUNNER_OS:-}" == Linux ]] || {
  echo 'Installer integration requires an ephemeral GitHub-hosted Linux runner.' >&2
  exit 1
}
release="${INSTALLER_TEST_RELEASE:?published release required}"
[[ "$release" =~ ^main-[0-9a-f]{12}$ ]] || exit 1
repo="$(cd "$(dirname "$0")/../../.." && pwd)"
work="$(mktemp -d "${RUNNER_TEMP:?}/strato-installer.XXXXXX")"
project="strato-installer-${GITHUB_RUN_ID:?}-${GITHUB_RUN_ATTEMPT:?}"
node="$project-node"
old_node="$project-ubuntu24"
image="$project-systemd"
old_image="$project-systemd24"
network="${project}_default"
compose=(docker compose -p "$project" -f "$work/compose/docker-compose.yml" -f "$work/compose/installer-ci.yml")

cleanup() {
  local rc=$?
  # Service state and bounded logs aid debugging; never print the root-only
  # bootstrap cache, SPIRE key/token files, or generated .env.
  if (( rc != 0 )); then
    "${compose[@]}" ps -a || true
    docker exec "$node" systemctl --failed --no-pager || true
    docker exec "$node" journalctl --no-pager -n 100 -u strato-agent.service \
      -u spire-agent.service -u spiffe-helper.service -u strato-alloy.service || true
  fi
  docker rm -f "$node" "$old_node" >/dev/null 2>&1 || true
  "${compose[@]}" down --volumes --remove-orphans >/dev/null 2>&1 || true
  docker image rm "$image" "$old_image" >/dev/null 2>&1 || true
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

# Only source of the admin key is the disposable database's bootstrap command.
# Mask both short-lived fixture credentials before they can appear in logs.
bootstrap="$("${compose[@]}" run --rm -T bootstrap 2>&1)"
admin_key="$(grep -oE 'sk_[A-Za-z0-9_]+' <<<"$bootstrap" | head -1)"
[[ -n "$admin_key" ]] || { echo 'Fixture bootstrap returned no key' >&2; exit 1; }
printf '::add-mask::%s\n' "$admin_key"
unset bootstrap
api() {
  local method="$1" path="$2" body="${3:-}"
  local args=(-fsS --max-time 30 -X "$method" -H "Authorization: Bearer $admin_key")
  [[ -z "$body" ]] || args+=(-H 'Content-Type: application/json' -d "$body")
  "${compose[@]}" exec -T control-plane curl "${args[@]}" "http://localhost:8080$path"
}

org="$(api GET /api/organizations | jq -er '(if type == "array" then . else .items end)[0].id')"
site="$(api GET /api/sites | jq -er '.items[0].id')"
token="$(api POST /api/agent-enrollments "$(jq -nc --arg name installer-fixture --arg org "$org" --arg site "$site" \
  '{agentName:$name,organizationId:$org,siteId:$site,expirationHours:1}')" | jq -er '.bootstrapToken')"
printf '::add-mask::%s\n' "$token"
[[ "$token" == enroll_v1_* ]]

docker build -t "$image" "$repo/deploy/agent/integration"
docker build --build-arg UBUNTU_VERSION=24.04 -t "$old_image" "$repo/deploy/agent/integration"

boot_host() {
  local name="$1" host_image="$2"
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

boot_host "$node" "$image"
boot_host "$old_node" "$old_image"

install_on() {
  local name="$1" uid="$2" version="$3"
  docker exec --user "$uid" "$name" bash /usr/local/share/installer-under-test.sh \
    --enrollment-token "$token" \
    --enrollment-api-url http://127.0.0.1:18080/api/agent-enrollments/bootstrap \
    --version "$version" --network-mode user
}

refuses() {
  local name="$1" uid="$2" version="$3" expected="$4"
  local output
  if output="$(install_on "$name" "$uid" "$version" 2>&1)"; then
    echo 'Installer unexpectedly accepted invalid preflight' >&2
    return 1
  fi
  printf '%s\n' "$output"
  grep -Fq "$expected" <<<"$output"
  docker exec "$name" test ! -e /var/lib/strato/enrollment-bootstrap-v1
  docker exec "$name" test ! -e /usr/local/bin/strato-agent
}

# Reuse exactly one token for all refusals, then a successful install. The
# absence of a host bootstrap cache plus successful redemption proves the
# earlier failures did not spend the token.
refuses "$node" 65534 "$release" 'must run as root'
refuses "$old_node" 0 "$release" 'Use Ubuntu 26.04 or newer'
# A reserved all-zero main tag has no checksum asset; exercise the real
# transport/preflight refusal instead of intercepting curl or apt.
refuses "$node" 0 main-000000000000 'no strato-agent to download'
docker rm -f "$old_node" >/dev/null

echo 'Fresh install'
install_on "$node" 0 "$release"

agent_online() {
  api GET /api/agents | jq -er --arg release "$release" '
    .items[] | select(.name == "installer-fixture" and .status == "online" and .version == $release)
    | select(.lastHeartbeat != null)
    | [.id, .lastHeartbeat] | @tsv'
}

services_healthy() {
  local unit
  for unit in spire-agent strato-agent spiffe-helper strato-alloy; do
    docker exec "$node" systemctl is-active --quiet "$unit.service" || return 1
  done
  docker exec "$node" /usr/local/bin/spire-agent healthcheck \
    -socketPath /var/run/spire/sockets/workload.sock >/dev/null 2>&1 &&
  docker exec "$node" test -s /var/lib/strato/alloy/certs/svid.pem
}

wait_healthy() {
  local not_before="$1" _attempt entry id heartbeat heartbeat_epoch
  for _attempt in $(seq 1 90); do
    if entry="$(agent_online 2>/dev/null)" && [[ -n "$entry" ]] &&
       read -r id heartbeat <<<"$entry" &&
       heartbeat_epoch="$(date -d "$heartbeat" +%s)" &&
       [[ "$heartbeat_epoch" -ge "$not_before" ]] &&
       services_healthy; then
      printf '%s\n' "$id"
      return 0
    fi
    sleep 2
  done
  echo 'Agent never sent a fresh heartbeat at the expected version with running companion services' >&2
  return 1
}

agent_id="$(wait_healthy 0)"
docker exec "$node" /usr/local/bin/strato-agent --version | grep -F "$release"
docker exec "$node" stat -c '%a' /var/lib/strato/enrollment-bootstrap-v1 | grep -qx 600
# A rerun must restart the installed agent, not just keep its old process.
original_pid="$(docker exec "$node" systemctl show --property=MainPID --value strato-agent.service)"
[[ "$original_pid" =~ ^[1-9][0-9]*$ ]]

# Install a second independently supervised Alloy before the rerun. Its
# binary is copied from the already checksum-verified release, and it has
# its own file paths, state and HTTP listener, as on an operator-owned host.
docker exec -i "$node" bash -s <<'NODE'
set -euo pipefail
install -d /etc/alloy /var/lib/alloy
install -m 0755 /usr/local/lib/strato/alloy /usr/local/bin/alloy
printf 'logging {\n  level = "info"\n}\n' > /etc/alloy/config.alloy
cat > /etc/systemd/system/alloy.service <<'UNIT'
[Unit]
Description=Operator Alloy
After=network-online.target
[Service]
ExecStart=/usr/local/bin/alloy run /etc/alloy/config.alloy --storage.path=/var/lib/alloy --server.http.listen-addr=127.0.0.1:12345
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now alloy.service
NODE
operator_pid="$(docker exec "$node" systemctl show --property=MainPID --value alloy.service)"
[[ "$operator_pid" =~ ^[1-9][0-9]*$ ]]
operator_hashes="$(docker exec "$node" sha256sum /usr/local/bin/alloy /etc/alloy/config.alloy /etc/systemd/system/alloy.service)"

echo 'Rerun on the same registered host with independent Alloy'
install_on "$node" 0 "$release"
# Do not accept the old registration's lingering online status: insist on a
# heartbeat sent after the rerun completed.
[[ "$(wait_healthy "$(date +%s)")" == "$agent_id" ]]
new_pid="$(docker exec "$node" systemctl show --property=MainPID --value strato-agent.service)"
[[ "$new_pid" =~ ^[1-9][0-9]*$ && "$new_pid" != "$original_pid" ]]
docker exec "$node" systemctl is-active --quiet alloy.service
[[ "$(docker exec "$node" systemctl show --property=MainPID --value alloy.service)" == "$operator_pid" ]]
[[ "$(docker exec "$node" sha256sum /usr/local/bin/alloy /etc/alloy/config.alloy /etc/systemd/system/alloy.service)" == "$operator_hashes" ]]
echo 'Installer fresh/retry/refusal checks passed (real systemd, user networking).'
