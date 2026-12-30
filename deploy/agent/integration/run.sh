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
legacy_node="$project-legacy"
operator_node="$project-operator"
image="$project-systemd"
old_image="$project-systemd24"
network="${project}_default"
compose=(docker compose -p "$project" -f "$work/compose/docker-compose.yml" -f "$work/compose/installer-ci.yml")

cleanup() {
  local rc=$? failed_node
  # Service state and bounded logs aid debugging; never print the root-only
  # bootstrap cache, SPIRE key/token files, or generated .env.
  if (( rc != 0 )); then
    "${compose[@]}" ps -a || true
    for failed_node in "$node" "$legacy_node" "$operator_node"; do
      if docker inspect "$failed_node" >/dev/null 2>&1; then
        docker exec "$failed_node" systemctl --failed --no-pager || true
        docker exec "$failed_node" journalctl --no-pager -n 100 -u strato-agent.service \
          -u spire-agent.service -u spiffe-helper.service -u strato-alloy.service -u alloy.service || true
      fi
    done
  fi
  docker rm -f "$node" "$old_node" "$legacy_node" "$operator_node" >/dev/null 2>&1 || true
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
token="$(enroll installer-fixture)"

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

options=(--network-mode user)
install_on() {
  local name="$1" uid="$2" version="$3" enrollment="$4"
  local installer="${5:-/usr/local/share/installer-under-test.sh}"
  docker exec --user "$uid" "$name" bash "$installer" \
    --enrollment-token "$enrollment" \
    --enrollment-api-url http://127.0.0.1:18080/api/agent-enrollments/bootstrap \
    --version "$version" "${options[@]}"
}

# A second run doesn't repeat the first one's options and must keep them.
rerun_on() {
  local name="$1" version="$2" enrollment="$3" options=()
  install_on "$name" 0 "$version" "$enrollment"
  docker exec "$name" grep -qxF 'network_mode = user' /etc/strato/host-setup.conf
  docker exec "$name" grep -qxF 'telemetry = yes' /etc/strato/host-setup.conf
  docker exec "$name" grep -qxF "applied_version = $version" /etc/strato/host-setup.conf
  docker exec "$name" test ! -e /usr/sbin/ovs-vswitchd
}

refuses() {
  local name="$1" uid="$2" version="$3" expected="$4"
  local output
  if output="$(install_on "$name" "$uid" "$version" "$token" 2>&1)"; then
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
install_on "$node" 0 "$release" "$token"

agent_online() {
  local agent_name="$1"
  api GET /api/agents | jq -er --arg name "$agent_name" --arg release "$release" '
    .items[] | select(.name == $name and .status == "online" and .version == $release)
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

agent_id="$(wait_healthy "$node" installer-fixture 0)"
docker exec "$node" /usr/local/bin/strato-agent --version | grep -F "$release"
docker exec "$node" stat -c '%a' /var/lib/strato/enrollment-bootstrap-v1 | grep -qx 600
# A rerun must restart the installed agent, not just keep its old process.
original_pid="$(docker exec "$node" systemctl show --property=MainPID --value strato-agent.service)"
[[ "$original_pid" =~ ^[1-9][0-9]*$ ]]

# Stage the real, checksum-verified Alloy binary from the first installation
# in the fixture's temporary directory. Reuse it on each host to model an
# independently managed copy without downloading another artifact.
docker cp "$node:/usr/local/lib/strato/alloy" "$work/operator-alloy"
operator_binary_sha="$(sha256sum "$work/operator-alloy" | awk '{print $1}')"

prepare_operator_alloy() {
  local host="$1"
  docker cp "$work/operator-alloy" "$host:/usr/local/bin/alloy"
  [[ "$(docker exec "$host" sha256sum /usr/local/bin/alloy | awk '{print $1}')" == "$operator_binary_sha" ]]
  docker exec -i "$host" bash -s <<'NODE'
set -euo pipefail
install -d /etc/alloy /var/lib/alloy
chmod 0755 /usr/local/bin/alloy
printf 'logging {\n  level = "info"\n}\n' > /etc/alloy/config.alloy
printf 'operator-owned-state\n' > /var/lib/alloy/fixture-marker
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
  # Wait for the operator's service to actually be serving before running
  # the installer; checking a just-started systemd PID alone can race a crash.
  local _attempt
  for _attempt in $(seq 1 30); do
    if docker exec "$host" curl -fsS --max-time 2 http://127.0.0.1:12345/-/ready >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  echo "Operator Alloy not ready on $host" >&2
  return 1
}

operator_hashes() {
  docker exec "$1" sha256sum /usr/local/bin/alloy /etc/alloy/config.alloy \
    /etc/systemd/system/alloy.service /var/lib/alloy/fixture-marker
}

operator_pid() {
  docker exec "$1" systemctl show --property=MainPID --value alloy.service
}

assert_operator_unchanged() {
  local host="$1" pid="$2" hashes="$3"
  docker exec "$host" systemctl is-active --quiet alloy.service
  [[ "$(operator_pid "$host")" == "$pid" ]]
  [[ "$(operator_hashes "$host")" == "$hashes" ]]
  docker exec "$host" curl -fsS --max-time 3 http://127.0.0.1:12345/-/ready >/dev/null
}

prepare_operator_alloy "$node"
original_operator_pid="$(operator_pid "$node")"
[[ "$original_operator_pid" =~ ^[1-9][0-9]*$ ]]
original_operator_hashes="$(operator_hashes "$node")"

echo 'Rerun on the same registered host with independent Alloy'
rerun_on "$node" "$release" "$token"
# Do not accept the old registration's lingering online status: insist on a
# heartbeat sent after the rerun completed.
[[ "$(wait_healthy "$node" installer-fixture "$(date +%s)")" == "$agent_id" ]]
new_pid="$(docker exec "$node" systemctl show --property=MainPID --value strato-agent.service)"
[[ "$new_pid" =~ ^[1-9][0-9]*$ && "$new_pid" != "$original_pid" ]]
assert_operator_unchanged "$node" "$original_operator_pid" "$original_operator_hashes"
docker rm -f "$node" >/dev/null

# Test the actual installer from the published main-94118430026b release,
# before the dedicated Strato Alloy directories/service were introduced. Use
# the SAME current released binary/control plane pair in both installs: this
# isolates installer-managed host state migration from agent wire upgrades.
legacy_revision=94118430026ba58d5fb0aeaa077a10a8af3eb1fa
legacy_sha=99159c50b72b0e85f27b11980a7511911538a654dbabbe2fdde57ba3bd0b1f11
curl --proto '=https' --fail --silent --show-error --location --retry 3 --max-time 60 \
  "https://raw.githubusercontent.com/samcat116/strato/$legacy_revision/deploy/agent/install.sh" \
  -o "$work/legacy-install.sh"
printf '%s  %s\n' "$legacy_sha" "$work/legacy-install.sh" | sha256sum --check
echo "Legacy released installer: main-${legacy_revision:0:12}; released control-plane/agent pair: $release"

boot_host "$legacy_node" "$image"
legacy_token="$(enroll installer-legacy-fixture)"
docker cp "$work/legacy-install.sh" "$legacy_node:/usr/local/share/legacy-installer.sh"
echo 'Install using historical released installer'
install_on "$legacy_node" 0 "$release" "$legacy_token" /usr/local/share/legacy-installer.sh
legacy_id="$(wait_healthy "$legacy_node" installer-legacy-fixture 0 alloy /var/lib/alloy/certs)"
[[ "$legacy_id" != "$agent_id" ]]
docker exec "$legacy_node" sh -c 'grep -qxF "Description=Grafana Alloy (Strato host telemetry)" /etc/systemd/system/alloy.service'
docker exec "$legacy_node" test ! -e /etc/systemd/system/strato-alloy.service
# Use markers that model an operator's config comment and retained state,
# without copying real metrics, journal records, keys, or credentials.
docker exec -i "$legacy_node" bash -s <<'NODE'
set -euo pipefail
printf '\n// installer CI retained config\n' >> /etc/alloy/config.alloy
printf 'installer CI retained state\n' > /var/lib/alloy/fixture-marker
NODE
legacy_config_hash="$(docker exec "$legacy_node" sha256sum /etc/alloy/config.alloy | awk '{print $1}')"
legacy_pid="$(docker exec "$legacy_node" systemctl show --property=MainPID --value strato-agent.service)"
[[ "$legacy_pid" =~ ^[1-9][0-9]*$ ]]

echo 'Upgrade host created by the historical released installer'
rerun_on "$legacy_node" "$release" "$legacy_token"
[[ "$(wait_healthy "$legacy_node" installer-legacy-fixture "$(date +%s)")" == "$legacy_id" ]]
upgraded_pid="$(docker exec "$legacy_node" systemctl show --property=MainPID --value strato-agent.service)"
[[ "$upgraded_pid" =~ ^[1-9][0-9]*$ && "$upgraded_pid" != "$legacy_pid" ]]
docker exec "$legacy_node" test ! -e /etc/systemd/system/alloy.service
if docker exec "$legacy_node" systemctl is-active --quiet alloy.service; then
  echo 'Legacy installer Alloy unit unexpectedly remains active' >&2
  exit 1
fi
[[ "$(docker exec "$legacy_node" sha256sum /etc/alloy/config.alloy.moved-to-strato | awk '{print $1}')" == "$legacy_config_hash" ]]
docker exec "$legacy_node" grep -qxF '// installer CI retained config' /etc/strato/alloy/config.alloy
docker exec "$legacy_node" grep -qxF 'installer CI retained state' /var/lib/strato/alloy/fixture-marker
docker exec "$legacy_node" test ! -e /var/lib/alloy
docker exec "$legacy_node" grep -qF '/var/lib/strato/alloy/certs/' /etc/strato/alloy/config.alloy
if docker exec "$legacy_node" grep -qF '/var/lib/alloy/' /etc/strato/alloy/config.alloy; then
  echo 'Migrated Alloy config retains the old certificate path' >&2
  exit 1
fi
docker rm -f "$legacy_node" >/dev/null

# Separately cover the first installation on a host that an operator already
# configured with Alloy. At this point no Strato files or enrollment exist.
boot_host "$operator_node" "$image"
prepare_operator_alloy "$operator_node"
docker exec "$operator_node" test ! -e /usr/local/bin/strato-agent
docker exec "$operator_node" test ! -e /var/lib/strato/enrollment-bootstrap-v1
fresh_operator_pid="$(operator_pid "$operator_node")"
[[ "$fresh_operator_pid" =~ ^[1-9][0-9]*$ ]]
fresh_operator_hashes="$(operator_hashes "$operator_node")"
operator_token="$(enroll installer-operator-fixture)"
echo 'First installation on a distinct host with an existing operator Alloy'
install_on "$operator_node" 0 "$release" "$operator_token"
operator_id="$(wait_healthy "$operator_node" installer-operator-fixture 0)"
[[ "$operator_id" != "$agent_id" && "$operator_id" != "$legacy_id" ]]
assert_operator_unchanged "$operator_node" "$fresh_operator_pid" "$fresh_operator_hashes"
echo 'Legacy installer migration and separate fresh operator-Alloy checks passed.'
echo 'Installer fresh/retry/refusal checks passed (real systemd, user networking).'
