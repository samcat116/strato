#!/usr/bin/env bash
# The installer with its defaults, so with OVN: a new host up to healthy
# dependencies, `strato-agent host setup`, a rerun, and a host of the last stable
# release. See README.md.
set -euo pipefail
previous="${INSTALLER_TEST_PREVIOUS_RELEASE:?last stable release required}"
[[ "$previous" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

node="$project-ovn"
previous_node="$project-previous"
central="$project-central"
central_image="$project-ovn-central"

# The hosts are containers, so Open vSwitch in them uses the runner's kernel.
sudo modprobe -a openvswitch geneve

# Hypervisors don't run the site's central OVN service. This is the one we ship.
build_image "$central_image" "$repo/deploy/ovn-central"
containers+=("$central")
docker run -d --name "$central" --network "$network" "$central_image" >/dev/null
central_address="$(docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$central")"
for _attempt in $(seq 1 30); do
  if docker exec "$central" ovn-nbctl --db=tcp:127.0.0.1:6641 --timeout=3 ls-list >/dev/null 2>&1; then break; fi
  sleep 1
done
docker exec "$central" ovn-nbctl --db=tcp:127.0.0.1:6641 --timeout=3 ls-list

# The one step that is an operator's: deploy/ovn-central/README.md.
point_at_central() {
  docker exec -i "$1" bash -s "$central_address" <<'NODE'
set -euo pipefail
config=/etc/strato/config.toml
# Above the first section of the file.
printf 'ovn_remote = "tcp:%s:6642"\novn_northbound = "tcp:%s:6641"\n' "$1" "$1" | cat - "$config" > "$config.new"
mv "$config.new" "$config"
systemctl restart strato-agent.service
NODE
}

agent() { # <agent> <jq filter>
  api GET /api/agents | jq -ec --arg name "$1" ".items[] | select(.name == \$name) | $2"
}

# Waits until the agent has reported, since that moment, that everything a new
# host needs works. Prints what it reported. Sandboxes need two things that the
# installer leaves to the operator, and the agent asks for them on every host.
wait_dependencies() { # <agent> <epoch>
  local _attempt
  for _attempt in $(seq 1 60); do
    if agent "$1" 'select((.dependencyObservationsReceivedAt // "1970-01-01T00:00:00Z"
          | sub("\\.[0-9]+"; "") | fromdateiso8601) >= '"$2"')
        | .dependencyObservations
        | select(["spire", "libvirt", "ovn_ovs", "coredns", "ceph_client", "qemu_img", "host_storage", "alloy"]
            - map(select(.desiredState == "required") | .id) == [])
        | map(select(.desiredState == "required"
            and (.functionalState != "healthy" or .compatibility != "compatible")) | .id)
        | select(. - ["firecracker", "sandbox_guest_image"] == [])' >/dev/null 2>&1; then
      report_dependencies "$1"
      return 0
    fi
    sleep 2
  done
  echo "$1 doesn't report that all its dependencies are healthy:" >&2
  report_dependencies "$1" >&2
  return 1
}

report_dependencies() {
  agent "$1" '.dependencyObservations[] | [.id, .desiredState, .supervisorState, .functionalState, .compatibility,
    .installedVersion, .reason.message]' || true
}

main_pid() {
  local pid
  pid="$(docker exec "$1" systemctl show --property=MainPID --value strato-agent.service)"
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  printf '%s\n' "$pid"
}

# host_setup <host> <options...>: the result as JSON, also when it fails. What it
# says about its progress goes to the log.
host_setup() {
  local host="$1"
  shift
  docker exec "$host" /usr/local/bin/strato-agent host setup --json "$@"
}

ids() { jq -c "[$1[].id] | sort"; }

# The installer and `host setup` have to agree on what a finished host is.
assert_up_to_date() {
  local plan
  plan="$(host_setup "$1" --dry-run)" || true
  if ! jq -e '.error == null and .host.mode == "managed" and .host.changes == []' <<<"$plan" >/dev/null; then
    echo "The installer has just run, but host setup of $release would still change this host." >&2
    echo 'This is expected only on a pull request that changes what both of them do. The run after the' >&2
    echo 'main build tests the two together.' >&2
    printf '%s\n' "$plan" >&2
    return 1
  fi
  docker exec "$1" grep -qxF "applied_version = $release" /etc/strato/host-setup.conf
}

boot_host "$node"
token="$(enroll installer-ovn-fixture)"
echo 'Fresh install with the default options'
install_on "$node" 0 "$release" "$token"
agent_id="$(wait_healthy "$node" installer-ovn-fixture 0)"
docker exec "$node" grep -qxF 'network_mode = ovn' /etc/strato/host-setup.conf
for unit in openvswitch-switch ovn-controller frr; do
  # One at a time: is-active is content with any one of several.
  docker exec "$node" systemctl is-active "$unit.service"
done
assert_up_to_date "$node"

echo 'Point the host at the central OVN service'
point_at_central "$node"
since="$(after_restart)"
[[ "$(wait_healthy "$node" installer-ovn-fixture "$since")" == "$agent_id" ]]
wait_dependencies installer-ovn-fixture "$since"
# The host has registered with the site's southbound database.
grep -qxF "$node" \
  <<<"$(docker exec "$central" ovn-sbctl --db=tcp:127.0.0.1:6642 --bare --columns=hostname find chassis)"

echo 'Rerun on the same host'
original_pid="$(main_pid "$node")"
config="$(docker exec "$node" cat /etc/strato/config.toml)"
install_on "$node" 0 "$release" "$token"
since="$(after_restart)"
[[ "$(wait_healthy "$node" installer-ovn-fixture "$since")" == "$agent_id" ]]
[[ "$(main_pid "$node")" != "$original_pid" ]]
[[ "$(docker exec "$node" cat /etc/strato/config.toml)" == "$config" ]]
wait_dependencies installer-ovn-fixture "$since"
assert_up_to_date "$node"

# An older host, as `host setup` sees it: older programs, a missing package, and
# settings that an earlier installer didn't make.
echo 'Make the host look older'
older() { # <url> <SHA-256> <member> <program>
  curl --proto '=https' -fsSL --retry 3 --max-time 120 "$1" -o "$work/older.tgz"
  printf '%s  %s\n' "$2" "$work/older.tgz" | sha256sum --check --quiet
  tar -xzf "$work/older.tgz" -C "$work" "$3"
  # Beside it and then a rename, because the program runs.
  docker cp "$work/$3" "$node:/usr/local/bin/$4.older"
  docker exec "$node" sh -c "chown root:root /usr/local/bin/$4.older && chmod 0755 /usr/local/bin/$4.older &&
    mv /usr/local/bin/$4.older /usr/local/bin/$4"
}
older https://github.com/spiffe/spire/releases/download/v1.15.2/spire-1.15.2-linux-amd64-musl.tar.gz \
  3874d07ffeb6640bafb9fe6a538de06151f155d5ed2f8e8a51f138d2f51b8105 spire-1.15.2/bin/spire-agent spire-agent
older https://github.com/coredns/coredns/releases/download/v1.11.4/coredns_1.11.4_linux_amd64.tgz \
  3dd1b565a6b72e04f7c19dc461ffcc7b8e013d520569aa163312384a5be307e5 coredns coredns
docker exec -i "$node" bash -s <<'NODE'
set -euo pipefail
DEBIAN_FRONTEND=noninteractive apt-get -q remove -y swtpm-tools
sed -i 's/^bgpd=yes/bgpd=no/' /etc/frr/daemons
sed -i '/^dynamic_ownership/d' /etc/libvirt/qemu.conf
virsh -c qemu:///system net-autostart default
NODE
behind='["coredns","frr-daemons","libvirt-config","libvirt-default-network","packages","spire-agent"]'
# Its steps don't restart the agent, and VMs depend on that.
original_pid="$(main_pid "$node")"

echo 'host setup --dry-run'
plan="$(host_setup "$node" --dry-run)"
printf '%s\n' "$plan"
[[ "$(ids .host.changes <<<"$plan")" == "$behind" ]]
[[ "$(ids .done <<<"$plan")" == '[]' ]]
grep -qF CoreDNS-1.11.4 <<<"$(docker exec "$node" /usr/local/bin/coredns -version)"

echo 'host setup --automatic, as Strato runs it'
result="$(host_setup "$node" --automatic)"
printf '%s\n' "$result"
[[ "$(ids .done <<<"$result")" == '["coredns"]' ]]
[[ "$(ids .host.changes <<<"$result")" == "$(jq -c '. - ["coredns"]' <<<"$behind")" ]]
[[ "$(docker exec "$node" /usr/local/bin/spire-agent --version 2>&1)" == 1.15.2 ]]

echo 'host setup --yes, as an operator runs it'
result="$(host_setup "$node" --yes)"
printf '%s\n' "$result"
[[ "$(ids .done <<<"$result")" == "$(jq -c '. - ["coredns"]' <<<"$behind")" ]]
[[ "$(main_pid "$node")" == "$original_pid" ]]
assert_up_to_date "$node"
docker exec "$node" grep -qx 'bgpd=yes' /etc/frr/daemons
docker exec "$node" pgrep -x bgpd >/dev/null
docker exec "$node" grep -qx 'dynamic_ownership = 1' /etc/libvirt/qemu.conf
docker exec "$node" sh -c 'command -v swtpm_setup' >/dev/null
docker exec "$node" systemctl restart strato-agent.service
since="$(after_restart)"
[[ "$(wait_healthy "$node" installer-ovn-fixture "$since")" == "$agent_id" ]]
wait_dependencies installer-ovn-fixture "$since"

# The real upgrade: the agent and the installer of the last stable release, then
# this checkout's installer with a current agent.
boot_host "$previous_node"
previous_token="$(enroll installer-previous-fixture)"
curl --proto '=https' -fsSL --retry 3 --max-time 60 \
  "https://github.com/samcat116/strato/releases/download/$previous/install.sh" -o "$work/previous-install.sh"
docker cp "$work/previous-install.sh" "$previous_node:/usr/local/share/previous-installer.sh"
echo "Install $previous with its own installer"
install_on "$previous_node" 0 "$previous" "$previous_token" /usr/local/share/previous-installer.sh
point_at_central "$previous_node"
alloy=(strato-alloy /var/lib/strato/alloy/certs)
if ! docker exec "$previous_node" test -e /etc/systemd/system/strato-alloy.service; then
  # v0.1.6 and older.
  alloy=(alloy /var/lib/alloy/certs)
fi
previous_id="$(agent_version="$previous" wait_healthy "$previous_node" installer-previous-fixture 0 "${alloy[@]}")"
[[ "$previous_id" != "$agent_id" ]]
previous_config="$(docker exec "$previous_node" cat /etc/strato/config.toml)"

echo "Upgrade the $previous host"
install_on "$previous_node" 0 "$release" "$previous_token"
since="$(after_restart)"
[[ "$(wait_healthy "$previous_node" installer-previous-fixture "$since")" == "$previous_id" ]]
[[ "$(docker exec "$previous_node" cat /etc/strato/config.toml)" == "$previous_config" ]]
wait_dependencies installer-previous-fixture "$since"
assert_up_to_date "$previous_node"
echo "Installer checks with OVN passed: new host, rerun, host setup, upgrade from $previous."
