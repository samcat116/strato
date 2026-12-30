#!/usr/bin/env bash
# Updates small stand-in deployments with update.sh and the real Docker. They
# have a real PostgreSQL. SPIRE's stand-in refuses to skip a version, and the
# control plane's stand-in answers the agent check as it is told to.
set -euo pipefail

compose_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
# Images and versions that no real deployment has.
image=ghcr.io/samcat116/strato-control-plane
old=v0.0.1
new=v0.0.2
broken=v0.0.3
old_main=main-000000000001
new_main=main-000000000002
spire_versions="0.8.4 0.9.6 0.10.1 0.11.0"

cleanup() {
  local directory tag
  for directory in "$work/archive" "$work/clone/deploy/compose"; do
    if [[ -f "$directory/docker-compose.yml" ]]; then
      (cd "$directory" && docker compose --progress quiet down -v --remove-orphans --timeout 1 > /dev/null 2>&1) || true
    fi
  done
  # Volumes of services that the last version there doesn't have.
  docker volume ls -q --filter name=strato-update-test- | grep -E -- "-$$_" | xargs -r docker volume rm > /dev/null 2>&1 || true
  for tag in "$old" "$new" "$broken" "$old_main" "$new_main"; do docker rmi -f "$image:$tag" > /dev/null 2>&1 || true; done
  for tag in $spire_versions; do docker rmi -f "strato-spire-helper:$tag" > /dev/null 2>&1 || true; done
  rm -rf "$work"
}
trap cleanup EXIT

fail() {
  echo "not ok: $1" >&2
  if [[ -f "$work/output" ]]; then sed 's/^/    /' "$work/output" >&2; fi
  exit 1
}
ok() { echo "ok: $1"; }

# --- The versions ---------------------------------------------------------------

mkdir -p "$work/bin" "$work/image" "$work/web"
cat > "$work/image/curl" <<'STUB'
#!/bin/sh
printf '{"version": "%s"}\n' "$STRATO_VERSION"
STUB
cat > "$work/image/start" <<'STUB'
#!/bin/sh
if [ "$1" = update-check ]; then
  # A table that the test fills, in place of the real agents.
  left="$(PGPASSWORD=test psql -h db -U strato -d strato -Atc 'select name from left_behind')" || exit 1
  if [ -n "$left" ]; then echo "Left behind: $left"; exit 3; fi
  echo "Every agent can work with this version."
  exit 0
fi
if [ "$BROKEN" = yes ]; then echo "broken on purpose"; exit 1; fi
PGPASSWORD=test psql -h db -U strato -d strato -qc "insert into started values ('$STRATO_VERSION')" || exit 1
exec sleep infinity
STUB
cat > "$work/image/Dockerfile" <<'STUB'
FROM postgres:16-alpine
ARG VERSION
ARG COMMIT
ARG BROKEN=no
ENV STRATO_VERSION=$VERSION STRATO_GIT_SHA=$COMMIT BROKEN=$BROKEN
COPY --chmod=755 curl start /usr/local/bin/
ENTRYPOINT ["/usr/local/bin/start"]
CMD ["serve"]
STUB
build_control_plane() { # VERSION [COMMIT [BROKEN]]
  docker build --quiet -t "$image:$1" --build-arg "VERSION=$1" --build-arg "COMMIT=${2:-}" \
    --build-arg "BROKEN=${3:-no}" "$work/image" > /dev/null
}

make_files() { # DIR VERSION SPIRE_VERSION
  mkdir -p "$1/spiffe"
  # With steps between the stand-in's versions instead of SPIRE's own.
  sed 's/^SPIRE_STEPS=.*/SPIRE_STEPS="0.8.4 0.9.6 0.10.1 0.11.0"/' "$compose_dir/update.sh" > "$1/update.sh"
  cat > "$1/setup.sh" <<'STUB'
#!/bin/bash
cd "$(dirname "$0")"
grep -q '^KEY_SERVICE_UNSEAL_KEY=' .env || echo KEY_SERVICE_UNSEAL_KEY=generated >> .env
STUB
  cat > "$1/spiffe/Dockerfile" <<'STUB'
FROM alpine
ARG SPIRE_VERSION
ENV SPIRE_VERSION=$SPIRE_VERSION
COPY --chmod=755 spire-server /usr/local/bin/
STUB
  cat > "$1/spiffe/spire-server" <<'STUB'
#!/bin/sh
if [ "$1" = --version ]; then echo "$SPIRE_VERSION"; exit; fi
data=/var/lib/spire/server/version
minor() { echo "$1" | cut -d. -f2; }
before="$(cat $data 2>/dev/null || echo "$SPIRE_VERSION")"
difference=$(($(minor "$SPIRE_VERSION") - $(minor "$before")))
if [ "$difference" -lt 0 ] || [ "$difference" -gt 1 ]; then echo "can't go from $before to $SPIRE_VERSION"; exit 1; fi
echo "$SPIRE_VERSION" > $data
exec sleep infinity
STUB
  echo "nginx of $2" > "$1/nginx.conf"
  echo "the same in every version" > "$1/prometheus.yml"
  cat > "$1/docker-compose.yml" <<STUB
services:
  db:
    image: postgres:16-alpine
    environment: { POSTGRES_USER: strato, POSTGRES_DB: strato, POSTGRES_PASSWORD: test }
    volumes: ["db:/var/lib/postgresql/data", "./init.sql:/docker-entrypoint-initdb.d/init.sql:ro"]
    healthcheck: { test: [CMD, pg_isready, -h, 127.0.0.1, -U, strato], interval: 1s, retries: 60 }
  spire-server:
    build: { context: ./spiffe, args: { SPIRE_VERSION: "\${SPIRE_VERSION:-$3}" } }
    image: strato-spire-helper:\${SPIRE_VERSION:-$3}
    command: [spire-server, run]
    init: true
    volumes: ["spire:/var/lib/spire/server"]
    healthcheck: { test: [CMD, test, -f, /var/lib/spire/server/version], interval: 1s, retries: 10 }
  control-plane: &control-plane
    image: $image:\${STRATO_VERSION:-$2}
    init: true
    restart: unless-stopped
    environment: { DATABASE_HOST: db }
    depends_on: { db: { condition: service_healthy } }
  bootstrap:
    <<: *control-plane
    restart: "no"
    profiles: [tools]
  proxy:
    image: alpine
    init: true
    command: [sleep, infinity]
    volumes: ["./nginx.conf:/nginx.conf:ro", "./prometheus.yml:/prometheus.yml:ro"]
STUB
  # Each version has a service that the other one lacks.
  if [[ "$2" == "$old" || "$2" == "$old_main" ]]; then
    printf '  retired:\n    image: alpine\n    init: true\n    command: [sleep, infinity]\n' >> "$1/docker-compose.yml"
  else
    mkdir -p "$1/added"
    echo "new" > "$1/added/file"
    # shellcheck disable=SC2016 # Expanded by Compose.
    printf '  key-service:\n    image: alpine\n    init: true\n    command: [sleep, infinity]\n    environment: { KEY: "${KEY_SERVICE_UNSEAL_KEY:?run setup.sh}" }\n    volumes: ["keys:/openbao/file"]\n' \
      >> "$1/docker-compose.yml"
  fi
  printf 'volumes: { db: {}, spire: {}, keys: {} }\n' >> "$1/docker-compose.yml"
  cat > "$1/init.sql" <<'STUB'
create table started (version text);
create table left_behind (name text);
create table kept (value text);
insert into kept values ('before');
STUB
}

for version in "$old:0.8.4" "$new:0.11.0" "$broken:0.11.0"; do
  spire="${version##*:}"
  version="${version%:*}"
  directory="strato-${version#v}-compose"
  make_files "$work/web/$directory" "$version" "$spire"
  tar -czf "$work/web/$directory.tar.gz" -C "$work/web" "$directory"
done

# GitHub's part.
cat > "$work/bin/curl" <<STUB
#!/usr/bin/env bash
url="\${!#}"
case "\$url" in
  */releases/latest) printf 'https://github.com/samcat116/strato/releases/tag/$new' ;;
  https://api.github.com/*/releases\?*) cat "$work/web/releases.json" ;;
  */releases/download/*) cat "$work/web/\${url##*/}" ;;
  *) echo "unexpected: \$url" >&2; exit 22 ;;
esac
STUB
# As GitHub sorts them, which isn't always by time. The newest is still a draft.
cat > "$work/web/releases.json" <<STUB
[{"tag_name": "main-00000000000d", "draft": true, "published_at": null},
 {"tag_name": "$old_main", "draft": false, "published_at": "2026-01-01T00:00:00Z"},
 {"tag_name": "$new_main", "draft": false, "published_at": "2026-01-02T00:00:00Z"},
 {"tag_name": "v0.0.9", "draft": false, "published_at": "2026-01-03T00:00:00Z"}]
STUB
# Docker, but reading a dump can be made to fail.
cat > "$work/bin/docker" <<STUB
#!/usr/bin/env bash
if [[ "\${FAIL_BACKUP:-}" == yes && "\$*" == *"pg_restore --file"* ]]; then exit 1; fi
exec "$(command -v docker)" "\$@"
STUB
chmod +x "$work/bin/curl" "$work/bin/docker"

build_control_plane "$old" &
build_control_plane "$new" &
build_control_plane "$broken" "" yes &
wait

# --- A deployment from a release archive ------------------------------------------

update() { PATH="$work/bin:$PATH" bash "$dir/update.sh" "$@" > "$work/output" 2>&1; }
refused() { # EXPECTED ARGUMENTS...
  local expected="$1" before
  shift
  before="$(state)"
  if update "$@"; then fail "not refused: $expected"; fi
  grep -qF "$expected" "$work/output" || fail "refused without saying: $expected"
  [[ "$(state)" == "$before" ]] || fail "changed something although it refused: $expected"
}
# Containers with their start times, and every file but what the script keeps.
state() {
  (cd "$dir" && docker compose ps -aq | sort | xargs docker inspect --format '{{.Id}} {{.State.StartedAt}}'
    find . -path ./.update -prune -o -path ./backups -prune -o -type f -exec cksum {} + | sort)
}
sql() { (cd "$dir" && docker compose exec -T db psql -U strato -d strato -Atc "$1" < /dev/null); }
service() { (cd "$dir" && docker compose exec -T "$@" < /dev/null); }
version_running() { service control-plane curl; }
backup_of() { find "$dir/backups" -mindepth 1 -maxdepth 1 -name "*-$1" | sort | tail -n 1; }

dir="$work/archive"
cp -R "$work/web/strato-${old#v}-compose" "$dir"
printf 'STRATO_VERSION=%s\nCOMPOSE_PROJECT_NAME=strato-update-test-%s\nMINE=kept\n' "$old" "$$" > "$dir/.env"
chmod 600 "$dir/.env"
echo "changed by the operator" >> "$dir/prometheus.yml"
(cd "$dir" && docker compose --progress quiet up -d --wait 2> /dev/null)

sql "insert into left_behind values ('host-7')" > /dev/null
refused "Left behind: host-7"
ok "stops before it changes anything if an agent would be left behind"
sql "delete from left_behind" > /dev/null

echo "changed by the operator" >> "$dir/nginx.conf"
refused "  nginx.conf"
if grep -q prometheus.yml "$work/output"; then fail "named a file that the new version doesn't change"; fi
cp "$work/web/strato-${old#v}-compose/nginx.conf" "$dir/nginx.conf"
rm -rf "$dir/.update"
ok "names a file that both the operator and the new version changed"

refused "is not a version" nonsense
before="$(state)"
update --check || fail "--check failed"
grep -q "Updating to $new" "$work/output" || fail "didn't find the newest release"
[[ "$(state)" == "$before" && ! -e "$dir/backups" && ! -e "$dir/.update" ]] || fail "--check changed something"
ok "--check finds the newest release and changes nothing"

if FAIL_BACKUP=yes update; then fail "went on without a backup"; fi
grep -q "nothing was updated" "$work/output" || fail "didn't say that nothing was updated"
[[ "$(version_running)" == *"$old"* && -z "$(ls "$dir/backups")" ]] || fail "$old doesn't run after a failed backup"
service spire-server true || fail "SPIRE doesn't run after a failed backup"
ok "starts the old version again if the backup fails"

update || fail "the update failed"
[[ "$(version_running)" == *"$new"* ]] || fail "$new doesn't run"
[[ "$(sql 'select value from kept')" == before ]] || fail "the data is gone"
grep -q "in these steps: 0.9.6 0.10.1 0.11.0" "$work/output" || fail "wrong SPIRE steps"
[[ "$(service spire-server cat /var/lib/spire/server/version)" == 0.11.0 ]] || fail "SPIRE isn't at its new version"
grep -qx "STRATO_VERSION=$new" "$dir/.env" && grep -qx MINE=kept "$dir/.env" \
  && grep -qx KEY_SERVICE_UNSEAL_KEY=generated "$dir/.env" || fail "wrong .env"
[[ "$(service proxy cat /nginx.conf)" == "nginx of $new" ]] || fail "the proxy still has the old nginx.conf"
grep -q "changed by the operator" "$dir/prometheus.yml" || fail "the operator's change is gone"
[[ -f "$dir/added/file" && -z "$(cd "$dir" && docker compose ps -a --format '{{.Service}}' | grep retired)" ]] \
  || fail "the services or files aren't those of $new"
backup="$(backup_of "$old")"
[[ -z "$(find "$backup" -maxdepth 1 -type f -perm /077)" && -z "$(find "$backup" -maxdepth 0 -perm /077)" ]] \
  || fail "others can read the backup"
ok "updates with the data, the settings and the operator's changes intact, and SPIRE step by step"

before="$(state)"
update "$new" || fail "a second run failed"
grep -q "already there" "$work/output" && [[ "$(state)" == "$before" ]] || fail "a second run did something"
ok "does nothing at a second run"

sql "update kept set value = 'after'" > /dev/null
if STRATO_UPDATE_TIMEOUT_SECONDS=5 update "$broken"; then fail "a broken version counted as healthy"; fi
grep -q "broken on purpose" "$work/output" || fail "doesn't show why it isn't healthy"
command="$(sed -n 's/^  bash \(.*--go-back.*\)$/\1/p' "$work/output")"
[[ "$command" == "$(backup_of "$new")/update.sh --go-back $(backup_of "$new")" ]] || fail "doesn't say how to go back"
# shellcheck disable=SC2086 # The command as printed.
bash $command > "$work/output" 2>&1 || fail "couldn't go back from the broken version"
[[ "$(version_running)" == *"$new"* && "$(sql 'select value from kept')" == after ]] || fail "$new isn't back as it was"
ok "says how to go back from a version that doesn't start, and that works"

update --go-back "$backup" || fail "going back failed"
[[ "$(version_running)" == *"$old"* && "$(sql 'select value from kept')" == before ]] || fail "$old isn't back as it was"
[[ "$(service spire-server cat /var/lib/spire/server/version)" == 0.8.4 ]] || fail "SPIRE isn't back at its old version"
[[ "$(cat "$dir/nginx.conf")" == "nginx of $old" && ! -e "$dir/added/file" ]] || fail "the files aren't those of $old"
service retired true || fail "a service of $old is missing"
[[ -z "$(cd "$dir" && docker compose ps -a --format '{{.Service}}' | grep key-service)" ]] || fail "a service of $new is left"
ok "goes back with the data and the files from before the update"

# --- A git checkout -----------------------------------------------------------------

export GIT_CONFIG_GLOBAL="$work/gitconfig"
git config --global user.name test
git config --global user.email test@example.invalid
git config --global init.defaultBranch main
git config --global "url.$work/origin.insteadOf" https://github.com/samcat116/strato.git
git init --quiet "$work/origin"
mkdir -p "$work/origin/control-plane"
echo source > "$work/origin/control-plane/file"
printf '.env\n/deploy/compose/backups/\n/deploy/compose/.update/\n' > "$work/origin/.gitignore"
commit_version() { # VERSION SPIRE_VERSION
  rm -rf "$work/origin/deploy"
  make_files "$work/origin/deploy/compose" "$1" "$2"
  git -C "$work/origin" add -A
  git -C "$work/origin" commit --quiet -m "$1"
  git -C "$work/origin" tag "$1"
  build_control_plane "$1" "$(git -C "$work/origin" rev-parse HEAD)"
}
commit_version "$old_main" 0.10.1
git clone --quiet "$work/origin" "$work/clone"
commit_version "$new_main" 0.11.0

dir="$work/clone/deploy/compose"
printf 'STRATO_VERSION=%s\nCOMPOSE_PROJECT_NAME=strato-update-test-git-%s\n' "$old_main" "$$" > "$dir/.env"
(cd "$dir" && docker compose --progress quiet up -d --wait 2> /dev/null)

echo "changed by the operator" >> "$dir/nginx.conf"
refused "git stash && git merge --ff-only $new_main && git stash pop"
git -C "$dir" checkout --quiet nginx.conf
echo "changed by the operator" >> "$dir/prometheus.yml"
update || fail "updating the checkout failed"
[[ "$(version_running)" == *"$new_main"* ]] || fail "$new_main doesn't run"
[[ "$(git -C "$dir" rev-parse HEAD)" == "$(git -C "$work/origin" rev-parse HEAD)" ]] || fail "the checkout isn't at $new_main"
grep -q "changed by the operator" "$dir/prometheus.yml" || fail "the operator's change in the checkout is gone"
update || fail "a second run in the checkout failed"
grep -q "already there" "$work/output" || fail "a second run in the checkout did something"
ok "moves a git checkout to the newest build of main, and keeps the operator's changes"

update --go-back "$(backup_of "$old_main")" || fail "going back in the checkout failed"
[[ "$(version_running)" == *"$old_main"* && "$(git -C "$dir" describe --tags)" == "$old_main" ]] \
  || fail "the checkout isn't back at $old_main"
ok "goes back in a git checkout"
