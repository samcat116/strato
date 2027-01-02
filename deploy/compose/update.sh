#!/usr/bin/env bash
#
# Update the Strato deployment in this directory to a newer version.
#
# Checks first that every agent can work with the new version, and changes
# nothing if one can't. Then it backs up the database, SPIRE and the key
# service, steps SPIRE through the versions in between, starts the new version
# and waits until every service is healthy. The site is away for about a minute
# in the meantime. VMs keep running.
#
# Usage:
#   ./update.sh                    # the newest release, or the newest build of
#                                  # main if this deployment runs one
#   ./update.sh v0.1.7             # this version
#   ./update.sh --check            # everything up to the first change
#   ./update.sh --go-back BACKUP   # restore a backup that an update made, with
#                                  # the version it came from
#
# Options:
#   --dir DIR                   the deployment, if it isn't where this script is
#   --files DIR                 take the new files from here, don't download them
#   --replace-files             replace files that you changed. The backup keeps them
#   --database-is-backed-up     for a database outside Compose: you have a backup
#   --database-is-restored      the same for --go-back: you have restored it
#
# A deployment without this script (v0.1.6 and older) starts it with:
#   curl -fsSL https://github.com/samcat116/strato/releases/latest/download/update.sh | bash
#
# --dir, --files, --check, --replace-files and --database-is-backed-up are how one
# version of this script starts the next one, so they have to keep their meaning.
set -euo pipefail

REPOSITORY="samcat116/strato"
CONTROL_PLANE_IMAGE="ghcr.io/samcat116/strato-control-plane"
FRONTEND_IMAGE="ghcr.io/samcat116/strato-frontend"

# SPIRE supports updating its server by one minor version at a time. The newest
# patch of each, up to the one that docker-compose.yml pins.
SPIRE_STEPS="1.10.4 1.11.3 1.12.6 1.13.6 1.14.9 1.15.5 1.16.1"

# How long the new version may take to become healthy. The control plane alone
# may spend five minutes on migrations.
HEALTH_TIMEOUT_SECONDS="${STRATO_UPDATE_TIMEOUT_SECONDS:-900}"

say() { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
die() {
  printf '\nError: %s\n' "$1" >&2
  shift
  if [[ $# -gt 0 ]]; then printf '%s\n' "$@" >&2; fi
  exit 1
}

# --- .env ---------------------------------------------------------------------

env_value() { # KEY FILE
  sed -n "s/^$1=//p" "$2" | tail -n 1 | sed -e 's/[[:space:]]*$//' -e "s/^[\"']\(.*\)[\"']\$/\1/"
}

# Keeps the file itself, with its owner and mode.
set_env_value() { # KEY VALUE FILE
  local updated
  updated="$(awk -v key="$1" -v value="$2" '
    index($0, key "=") == 1 { if (!done) print key "=" value; done = 1; next }
    { print }
    END { if (!done) print key "=" value }' "$3")"
  printf '%s\n' "$updated" > "$3"
}

# --- Compose ------------------------------------------------------------------

# The project whose control plane was started from this directory, whatever name
# it has.
find_project() {
  local name directory
  project=""
  while IFS=$'\t' read -r name directory; do
    if [[ -n "$directory" && "$directory" -ef "$dir" ]]; then project="$name"; fi
  done < <(docker ps -a --filter label=com.docker.compose.service=control-plane \
    --format '{{.Label "com.docker.compose.project"}}{{"\t"}}{{.Label "com.docker.compose.project.working_dir"}}')
  [[ -n "$project" ]] || die "No Strato control plane was started from $dir. Start it with 'docker compose up -d' first."
}

# The deployment as its files describe it.
compose() { (cd "$dir" && docker compose -p "$project" "$@"); }

# Its containers, without reading the files. Those may be newer than the
# containers and need settings that .env doesn't have yet.
containers() { (cd / && env -u COMPOSE_FILE docker compose -p "$project" "$@"); }

# The deployment as the new version will have it: its Compose file and settings,
# with the operator's own override files, before any of it is in place.
staged_compose() {
  (cd "$dir" && docker compose -p "$project" --project-directory "$dir" --env-file "$work/env/.env" \
    "${staged_files[@]}" "$@")
}

find_staged_files() {
  local spec override entry
  staged_files=()
  spec="${COMPOSE_FILE:-$(env_value COMPOSE_FILE "$dir/.env")}"
  if [[ -z "$spec" ]]; then
    staged_files=(-f "$files/docker-compose.yml")
    for override in docker-compose.override.yml docker-compose.override.yaml; do
      if [[ -f "$dir/$override" ]]; then staged_files+=(-f "$dir/$override"); fi
    done
    return
  fi
  while IFS= read -r entry; do
    case "$entry" in
      docker-compose.yml | ./docker-compose.yml | "$dir/docker-compose.yml") entry="$files/docker-compose.yml" ;;
      /*) ;;
      *) entry="$dir/$entry" ;;
    esac
    staged_files+=(-f "$entry")
  done < <(printf '%s\n' "$spec" | tr "${COMPOSE_PATH_SEPARATOR:-:}" '\n')
}

container() { # SERVICE
  docker ps -aq --filter "label=com.docker.compose.project=$project" --filter label=com.docker.compose.oneoff=False \
    --filter "label=com.docker.compose.service=$1" | head -n 1
}

container_env() { # CONTAINER KEY
  docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$1" | sed -n "s/^$2=//p" | tail -n 1
}

# The volume (or directory) that a container has at a path.
mount_source() { # CONTAINER PATH
  docker inspect --format '{{range .Mounts}}{{if eq .Destination "'"$2"'"}}{{if .Name}}{{.Name}}{{else}}{{.Source}}{{end}}{{end}}{{end}}' "$1"
}

# Prints what isn't healthy yet, one service per line. Fails if a service keeps
# crashing, because waiting won't help then.
unhealthy_services() {
  local id line crashing=false
  for id in $(containers ps -aq); do
    line="$(docker inspect --format \
      '{{index .Config.Labels "com.docker.compose.service"}} {{.State.Status}} {{.State.ExitCode}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.RestartCount}}' \
      "$id" 2>/dev/null)" || continue
    # shellcheck disable=SC2086 # Five words.
    set -- $line
    case "$2 $3 $4" in
      "running "*" healthy" | "running "*" none" | "exited 0 "*) continue ;;
    esac
    if [[ "$2" == exited ]]; then
      echo "$1 (stopped with exit code $3)"
      crashing=true
    elif [[ "$2" == running ]]; then
      echo "$1 ($4)"
    else
      echo "$1 ($2)"
    fi
    if [[ "$5" -ge 5 ]]; then crashing=true; fi
  done
  [[ "$crashing" == false ]]
}

wait_until_healthy() {
  local deadline=$((SECONDS + HEALTH_TIMEOUT_SECONDS)) waiting service crashing=0
  while true; do
    # A one-off failure can be a service that waits for another one.
    if waiting="$(unhealthy_services)"; then crashing=0; else crashing=$((crashing + 1)); fi
    if [[ -z "$waiting" ]]; then return 0; fi
    if [[ "$SECONDS" -ge "$deadline" || "$crashing" -ge 10 ]]; then break; fi
    sleep 3
  done
  say "Not healthy:"
  while IFS= read -r service; do
    say "  $service"
    # The others need the control plane, so its log is the one to read.
    if [[ "$waiting" != *"control-plane ("* || "$service" == "control-plane ("* ]]; then
      containers logs --no-log-prefix --tail 15 "${service%% *}" 2>&1 | sed 's/^/    /' || true
    fi
  done <<< "$waiting"
  return 1
}

# --- Versions and files -------------------------------------------------------

version_less() { # A B, as in 1.9.6 < 1.10.4
  local -a a b
  local i
  IFS=. read -r -a a <<< "$1"
  IFS=. read -r -a b <<< "$2"
  for i in 0 1 2; do
    if ((${a[i]:-0} != ${b[i]:-0})); then
      ((${a[i]:-0} < ${b[i]:-0}))
      return
    fi
  done
  return 1
}

newest_release() {
  local url
  url="$(curl -fsS -o /dev/null -w '%{redirect_url}' "https://github.com/$REPOSITORY/releases/latest")"
  if [[ "$url" == */releases/tag/* ]]; then printf '%s\n' "${url##*/}"; fi
}

# The newest build of main whose images and agent downloads are all published.
newest_main_build() {
  curl -fsS "https://api.github.com/repos/$REPOSITORY/releases?per_page=50" | tr ',' '\n' | awk -F'"' '
    $2 == "tag_name" { tag = $4 }
    $2 == "draft" { draft = ($3 ~ /true/) }
    $2 == "published_at" && !draft && tag ~ /^main-[0-9a-f]+$/ { print $4, tag }' | sort | tail -n 1 | cut -d ' ' -f 2
}

resolve_version() {
  local current
  case "$version" in
    "")
      current="$(env_value STRATO_VERSION "$dir/.env")"
      if [[ "${current:-$(files_version "$dir")}" == main* ]]; then version="$(newest_main_build)"; else version="$(newest_release)"; fi
      ;;
    main) version="$(newest_main_build)" ;;
    [0-9]*) version="v$version" ;;
  esac
  [[ -n "$version" ]] || die "Couldn't find out what the newest version is. Name the one you want, such as v0.1.7."
  [[ "$version" =~ ^(v[0-9][0-9A-Za-z.-]*|main-[0-9a-f]{12})$ ]] \
    || die "'$version' is not a version. Use a release, such as v0.1.7, or a build of main, such as main-0123456789ab."
}

# The version whose files these are. A release writes itself into them.
files_version() { # DIR
  sed -n 's/.*strato-control-plane:${STRATO_VERSION:-\([^}]*\)}.*/\1/p' "$1/docker-compose.yml" | head -n 1
}

# A clone of the repository updates through git. Anything else is a directory of
# files, also one that is tracked in a repository of the operator's own.
find_checkout() {
  checkout=""
  local top
  if top="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)"; then
    if [[ -d "$top/control-plane" && "$top/deploy/compose" -ef "$dir" ]]; then checkout="$top"; fi
  elif [[ -e "$dir/../../.git" && -d "$dir/../../control-plane" ]]; then
    die "git can't read this checkout:" "$(git -C "$dir" rev-parse 2>&1 || true)"
  fi
}

# The commit whose files the deployment will have: the new version's, unless the
# checkout already is at a later one.
checkout_target() {
  local target
  target="$(git -C "$checkout" rev-parse --verify --quiet "refs/tags/$version^{commit}")" \
    || die "This checkout doesn't know $version. Run update.sh without --files."
  if git -C "$checkout" merge-base --is-ancestor "$target" HEAD; then
    git -C "$checkout" rev-parse HEAD
  elif git -C "$checkout" merge-base --is-ancestor HEAD "$target"; then
    printf '%s\n' "$target"
  else
    die "This checkout has commits that $version doesn't have. Merge $version into it yourself, then run this again."
  fi
}

download_files() { # VERSION DIR
  local url
  mkdir -p "$2"
  if [[ "$1" == main-* ]]; then
    url="https://codeload.github.com/$REPOSITORY/tar.gz/refs/tags/$1"
    curl -fsSL "$url" | tar --no-same-owner -xzf - -C "$2" --strip-components=3 "strato-$1/deploy/compose" || return 1
    # As a release does, so that the next update knows whose files these are.
    sed "s/STRATO_VERSION:-main}/STRATO_VERSION:-$1}/g" "$2/docker-compose.yml" > "$2/docker-compose.yml.new"
    mv "$2/docker-compose.yml.new" "$2/docker-compose.yml"
  else
    url="https://github.com/$REPOSITORY/releases/download/$1/strato-${1#v}-compose.tar.gz"
    curl -fsSL "$url" | tar --no-same-owner -xzf - -C "$2" --strip-components=1 || return 1
  fi
}

fetch_files() {
  local target
  rm -rf "$work"
  mkdir -p "$work/files"
  # The settings go in here too, and they hold secrets. The files keep the modes
  # they come with, because containers read some of them as other users.
  chmod 700 "$work"
  if [[ -n "$checkout" ]]; then
    git -C "$checkout" fetch --quiet --no-tags "https://github.com/$REPOSITORY.git" "+refs/tags/$version:refs/tags/$version" \
      || die "Couldn't fetch $version. Does it exist?"
    if [[ "$(git -C "$checkout" rev-parse --is-shallow-repository)" == true ]]; then
      git -C "$checkout" fetch --quiet --no-tags --unshallow "https://github.com/$REPOSITORY.git" "refs/tags/$version"
    fi
    target="$(checkout_target)"
    git -C "$checkout" archive "$target:deploy/compose" | tar -xf - -C "$work/files"
  else
    download_files "$version" "$work/files" \
      || die "Couldn't download the files of $version. Does it exist, and is its release complete?"
  fi
  files="$work/files"
  [[ -f "$files/update.sh" ]] || die "$version is from before this command. It can only update to versions after v0.1.6."
}

# The files that the deployment got from its version, to tell the operator's
# changes from the new version's. Without them, every difference may be both.
find_old_files() {
  local from
  if [[ -n "$checkout" ]]; then return; fi
  rm -rf "$work/old"
  from="$(files_version "$dir")"
  # Copied out of the repository: the version that runs is the best guess.
  if [[ "$from" == main ]]; then from="$old_version"; fi
  download_files "$from" "$work/old" 2> /dev/null || rm -rf "$work/old"
}

# Relative paths of the files that the new version changes or adds. A file that
# only the operator changed isn't one of them.
changed_files() {
  local path from
  if [[ -n "$checkout" ]]; then
    from="$old_commit"
    if ! git -C "$checkout" rev-parse --verify --quiet "$from^{commit}" > /dev/null; then from=HEAD; fi
    git -C "$checkout/deploy/compose" diff --name-only --relative --diff-filter=d "$from" "$commit" -- .
    return
  fi
  (cd "$files" && find . -type f) | sed 's|^\./||' | sort | while IFS= read -r path; do
    if ! cmp -s "$files/$path" "$dir/$path" && ! cmp -s "$files/$path" "$work/old/$path"; then printf '%s\n' "$path"; fi
  done
}

# What the operator changed or added in the checkout, and git would have to
# overwrite to get to a commit.
files_in_the_way() { # COMMIT
  comm -12 \
    <(git -C "$checkout" diff --name-only HEAD "$1" | sort) \
    <({ git -C "$checkout" diff --name-only HEAD; git -C "$checkout" ls-files --others --exclude-standard; } | sort)
}

# Files that both the operator and the new version changed.
conflicting_files() {
  local path
  if [[ -n "$checkout" ]]; then
    files_in_the_way "$commit"
    return
  fi
  changed_files | while IFS= read -r path; do
    # This script may have been downloaded into a deployment that came without it.
    if [[ "$path" == update.sh ]]; then continue; fi
    if [[ -f "$dir/$path" ]] && ! cmp -s "$work/old/$path" "$dir/$path"; then printf '%s\n' "$path"; fi
  done
}

# --- Checks: nothing below changes the deployment -------------------------------

check_deployment() {
  local running db host
  find_project
  running="$(container control-plane)"
  db="$(container db)"
  old_version="$(container_env "$running" STRATO_VERSION)"
  old_version="${old_version:-unknown}"
  old_commit="$(container_env "$running" STRATO_GIT_SHA)"
  old_control_plane_image="$(docker inspect --format '{{.Image}}' "$running")"
  old_frontend_image="$(docker inspect --format '{{.Image}}' "$(container frontend)" 2>/dev/null || true)"

  host="$(container_env "$running" DATABASE_HOST)"
  external_database=false
  if [[ "${host:-db}" != db ]]; then
    external_database=true
    if [[ "$database_ready" != true && "$check_only" != true ]]; then
      die "The database is on $host, outside this deployment, so this can't back it up." \
        "Back it up, then run this again with --database-is-backed-up."
    fi
  elif [[ "$(docker inspect --format '{{.State.Health.Status}}' "$db" 2>/dev/null)" != healthy ]]; then
    die "The database isn't running. Start the deployment with 'docker compose up -d' first."
  fi

  spire_volume=""
  spire_from=""
  if [[ -n "$(container spire-server)" ]]; then
    spire_volume="$(mount_source "$(container spire-server)" /var/lib/spire/server)"
    spire_from="$(containers exec -T spire-server spire-server --version 2>&1 < /dev/null | sed -n 's/^\([0-9][0-9.]*\).*/\1/p' | head -n 1)"
    [[ -n "$spire_from" ]] || die "SPIRE isn't running. Start the deployment with 'docker compose up -d' first."
  fi
  key_service_volume=""
  if [[ -n "$(container key-service)" ]]; then
    key_service_volume="$(mount_source "$(container key-service)" /openbao/file)"
  fi
}

prepare_settings() {
  rm -rf "$work/env"
  mkdir -p "$work/env"
  cp "$dir/.env" "$work/env/.env"
  cp "$files/setup.sh" "$work/env/setup.sh"
  # Adds the secrets that the new version needs, and warns about old settings.
  bash "$work/env/setup.sh" > "$work/setup.log" 2>&1 || die "setup.sh failed:" "$(cat "$work/setup.log")"
  sed -n '/^WARNING/,/^$/p' "$work/setup.log"
  new_unseal_key=false
  if [[ -z "$(env_value KEY_SERVICE_UNSEAL_KEY "$dir/.env")" && -n "$(env_value KEY_SERVICE_UNSEAL_KEY "$work/env/.env")" ]]; then
    new_unseal_key=true
  fi
  set_env_value STRATO_VERSION "$version" "$work/env/.env"

  find_staged_files
  local problem
  problem="$(staged_compose config --quiet 2>&1)" || die "$version doesn't start with your settings:" "$problem"
  if staged_compose config 2>/dev/null | awk '/^  [^ ]/ { service = $1 } service == "control-plane:" && /^    build:/ { found = 1 } END { exit !found }'; then
    die "This deployment builds the control plane from source. Update the checkout, then run ./redeploy.sh --build all."
  fi
}

plan_spire() {
  local candidate image
  spire_steps=""
  spire_to=""
  image="$(staged_compose config --images spire-server 2>/dev/null | grep '^strato-spire-helper:' | head -n 1 || true)"
  if [[ -z "$spire_from" || -z "$image" ]]; then return; fi
  spire_to="${image##*:}"
  if version_less "$spire_to" "$spire_from"; then
    die "SPIRE $spire_from runs, and $version brings $spire_to. An older SPIRE can't read the data of a newer one."
  fi
  for candidate in $SPIRE_STEPS; do
    if version_less "$spire_from" "$candidate" && version_less "$candidate" "$spire_to"; then
      spire_steps="$spire_steps $candidate"
    fi
  done
  if [[ "$spire_from" != "$spire_to" ]]; then spire_steps="$spire_steps $spire_to"; fi
}

# Everything that takes long or can fail comes before the site goes away.
fetch_images() {
  local candidate
  staged_compose --progress quiet pull --policy missing --ignore-buildable \
    || die "Couldn't get the images of $version. If its release is only just out, they may not be ready."
  for candidate in $spire_steps $spire_to; do
    if ! docker image inspect "strato-spire-helper:$candidate" > /dev/null 2>&1 \
      || ! cmp -s "$files/spiffe/Dockerfile" "$dir/spiffe/Dockerfile"; then
      docker build --quiet --build-arg "SPIRE_VERSION=$candidate" -t "strato-spire-helper:$candidate" "$files/spiffe" > /dev/null \
        || die "Couldn't build the image of SPIRE $candidate."
    fi
  done
}

check_agents() {
  local status=0
  staged_compose --progress quiet run --rm --no-deps -T -e LOG_LEVEL=critical \
    -e OTEL_METRICS_ENABLED=false bootstrap update-check --env production < /dev/null \
    > "$work/check.log" 2>&1 || status=$?
  if [[ "$status" -ne 0 && "$status" -ne 3 ]]; then
    die "Couldn't check the agents. Nothing was changed." "$(cat "$work/check.log")"
  fi
  cat "$work/check.log"
  if [[ "$status" -eq 3 ]]; then
    die "$version can't take over yet. Nothing was changed." \
      "If agents would be left behind: update them first, and remove those whose hosts are gone." \
      "See https://github.com/$REPOSITORY/blob/main/docs/architecture/agent-updates.md#upgrade-order"
  fi
}

check_files() {
  local conflicts
  conflicts="$(conflicting_files)"
  if [[ -z "$conflicts" || ( -z "$checkout" && "$replace_files" == true ) ]]; then return; fi
  if [[ -n "$checkout" ]]; then
    die "You changed files that $version changes too. Nothing was updated." "$(sed 's/^/  /' <<< "$conflicts")" \
      "Bring them together first, then run this again. Move files away that git doesn't track." \
      "  git stash && git merge --ff-only $version && git stash pop"
  fi
  keep_work=true
  local reason="These files differ from what this deployment came with, and $version changes them too."
  if [[ ! -d "$work/old" ]]; then
    reason="Couldn't get the files that this deployment came with, to see whether you changed these, which $version replaces."
  fi
  die "$reason Nothing was updated." \
    "$(sed 's/^/  /' <<< "$conflicts")" \
    "If you changed them, make the same changes in the new files, which are in $files" \
    "Then use those files:" \
    "  bash $files/update.sh --dir $dir --files $files --replace-files $version"
}

# --- The update -----------------------------------------------------------------

archive_volume() { # VOLUME FILE
  docker run --rm -v "$1:/data:ro" alpine tar -C /data -cf - . > "$2"
  tar -tf "$2" > /dev/null
}

restore_volume() { # VOLUME FILE
  docker run --rm -i -v "$1:/data" alpine sh -c 'find /data -mindepth 1 -delete && tar -C /data -xf -' < "$2"
}

dump_database() { # FILE
  # shellcheck disable=SC2016 # Expanded in the container.
  containers exec -T db sh -c 'pg_dump -U "$POSTGRES_USER" -Fc "$POSTGRES_DB"' < /dev/null > "$1"
  # Reads all of it. A cut-off dump fails here.
  containers exec -T db pg_restore --file=/dev/null < "$1"
}

# Only what runs now: stopping must not depend on services that never existed.
stop_services() {
  local service
  for service in "$@"; do
    if [[ -n "$(container "$service")" ]]; then
      containers stop "$service" > /dev/null 2>&1 || die "Couldn't stop $service."
      stopped="$stopped $service"
    fi
  done
}

# A version can drop a service that the other one has. Its container would stay,
# running or not. Volumes always do.
remove_dropped_services() { # SERVICES_BEFORE SERVICES_AFTER
  local service id
  while IFS= read -r service; do
    id="$(docker ps -aq --filter "label=com.docker.compose.project=$project" \
      --filter "label=com.docker.compose.service=$service")"
    # shellcheck disable=SC2086 # A list of container ids.
    if [[ -n "$service" && -n "$id" ]]; then docker rm -f $id > /dev/null; fi
  done < <(comm -23 <(sort <<< "$1") <(sort <<< "$2"))
}

back_up() {
  local old_umask
  old_umask="$(umask)"
  umask 077
  backup="$dir/backups/$(date -u +%Y%m%dT%H%M%SZ)-$old_version"
  mkdir -p "$backup/files"
  cp "$self" "$backup/update.sh"
  cp "$dir/.env" "$backup/env"

  # The old control plane has to be gone before the dump, so that nothing it
  # still writes is missing from it.
  stop_services control-plane spire-server key-service
  if [[ "$external_database" == false ]]; then dump_database "$backup/database.dump"; fi
  if [[ -n "$spire_volume" ]]; then archive_volume "$spire_volume" "$backup/spire-server.tar"; fi
  if [[ -n "$key_service_volume" ]]; then archive_volume "$key_service_volume" "$backup/key-service.tar"; fi

  # The version that ran may have had a moving tag, or be gone from the registry
  # one day.
  docker tag "$old_control_plane_image" "$CONTROL_PLANE_IMAGE:$old_version"
  if [[ -n "$old_frontend_image" ]]; then docker tag "$old_frontend_image" "$FRONTEND_IMAGE:$old_version"; fi

  local path from=""
  if [[ -n "$checkout" ]]; then
    from="$(git -C "$checkout" rev-parse HEAD)"
    if [[ "$from" == "$commit" ]]; then
      # Pulled before the update. Go back to the files of the version that ran.
      if git -C "$checkout" merge-base --is-ancestor "$old_commit" HEAD 2>/dev/null; then from="$old_commit"; fi
    fi
  else
    while IFS= read -r path; do
      if [[ -f "$dir/$path" ]]; then
        mkdir -p "$backup/files/$(dirname "$path")"
        cp -p "$dir/$path" "$backup/files/$path"
      elif [[ "$path" != update.sh ]]; then
        printf '%s\n' "$path" >> "$backup/added"
      fi
    done < <(changed_files)
  fi
  cat > "$backup/info" <<INFO
version=$old_version
updated_to=$version
external_database=$external_database
spire_volume=$spire_volume
key_service_volume=$key_service_volume
project=$project
commit_before=$from
commit_after=$commit
INFO
  umask "$old_umask"
}

install_files() {
  local path source id parent services
  local -a changed=()
  services="$(compose config --services 2> /dev/null || true)"
  while IFS= read -r path; do changed+=("$path"); done < <(changed_files)
  if [[ -n "$checkout" ]]; then
    if [[ "$(git -C "$checkout" rev-parse HEAD)" != "$commit" ]]; then
      git -C "$checkout" merge --quiet --ff-only "$commit"
    fi
  else
    for path in ${changed[@]+"${changed[@]}"}; do
      mkdir -p "$dir/$(dirname "$path")"
      # A new file in its place, so that a running shell keeps the old one.
      cp -p "$files/$path" "$dir/$path.new"
      mv -f "$dir/$path.new" "$dir/$path"
    done
  fi
  cat "$work/env/.env" > "$dir/.env"
  remove_dropped_services "$services" "$(compose config --services)"

  # Compose doesn't notice a change inside a mounted file. Containers with one
  # are removed, so that they start again with the new one.
  outdated=""
  for id in $(containers ps -aq); do
    while IFS= read -r source; do
      [[ -n "$source" ]] || continue
      for path in ${changed[@]+"${changed[@]}"}; do
        parent="$path"
        while [[ "$parent" != . ]]; do
          if [[ "$source" -ef "$dir/$parent" ]]; then
            outdated="$outdated $id"
            break 3
          fi
          parent="$(dirname "$parent")"
        done
      done
    done < <(docker inspect --format '{{range .Mounts}}{{if eq .Type "bind"}}{{println .Source}}{{end}}{{end}}' "$id")
  done
  # shellcheck disable=SC2086 # A list of container ids.
  if [[ -n "$outdated" ]]; then docker rm -f $outdated > /dev/null; fi
}

step_spire() {
  local candidate
  for candidate in $spire_steps; do
    say "SPIRE $candidate"
    SPIRE_VERSION="$candidate" compose --progress quiet up -d --wait --no-deps spire-server || return 1
  done
}

runs_version() { # VERSION
  containers exec -T control-plane curl -fsS http://localhost:8080/health < /dev/null | tr -d ' ' | grep -qF "\"version\":\"$1\""
}

# What ends a run, whether or not it worked.
finish() {
  local status=$?
  trap - EXIT
  if [[ "$phase" == backup && "$status" -ne 0 ]]; then
    say ""
    say "The backup failed, so nothing was updated. Starting $old_version again."
    # shellcheck disable=SC2086 # A list of services.
    if [[ -n "$stopped" ]]; then containers start $stopped > /dev/null 2>&1 || say "It didn't start. Run 'docker compose up -d' in $dir."; fi
    if [[ -n "$backup" ]]; then rm -rf "$backup"; fi
  elif [[ "$phase" == update && "$status" -ne 0 ]]; then
    # After several tries, the first backup is the one of the version that worked.
    backup="$dir/backups/$(cat "$dir/backups/unfinished")"
    say ""
    say "The update to $version didn't finish. To look into it:"
    say "  cd $dir && docker compose ps -a && docker compose logs control-plane"
    say ""
    say "To try again:"
    say "  $dir/update.sh $version"
    say ""
    say "To go back to $(sed -n 's/^version=//p' "$backup/info"), with the data from before the update:"
    say "  bash $backup/update.sh --go-back $backup"
  elif [[ "$phase" == back && "$status" -ne 0 ]]; then
    say ""
    say "Going back didn't finish. The backup is unchanged, so you can run the same command again:"
    say "  bash $backup/update.sh --go-back $backup"
  fi
  # The new files may hold changes that the operator made in them by hand.
  if [[ "$status" -ne 0 && "$replace_files" == true ]]; then keep_work=true; fi
  if [[ "$keep_work" != true && -n "$work" ]]; then rm -rf "$work"; fi
  exit "$status"
}

update() {
  local started
  step "Checking $dir"
  check_deployment
  commit=""
  if [[ -n "$checkout" ]]; then commit="$(checkout_target)"; fi
  find_old_files
  prepare_settings
  say "Runs $old_version. Updating to $version."
  if [[ "$old_version" == "$version" && ! -e "$dir/backups/unfinished" ]] \
    && [[ "$(env_value STRATO_VERSION "$dir/.env")" == "$version" && -z "$(unhealthy_services || true)" ]]; then
    # The files may still be older, if only the images were updated. What a
    # checkout has beyond the images' commit is the operator's to start.
    if [[ -n "$checkout" && "$(git -C "$checkout" rev-parse HEAD)" == "$commit" ]] \
      || [[ -z "$checkout" && -z "$(changed_files)" ]]; then
      say "It is already there, and every service is healthy."
      return
    fi
  fi
  plan_spire
  check_files

  step "Getting the new images"
  fetch_images

  step "Asking $version about the agents"
  check_agents

  if [[ -n "$spire_steps" ]]; then say "SPIRE goes from $spire_from to $spire_to in these steps:$spire_steps."; fi
  if [[ "$check_only" == true ]]; then
    say ""
    say "Ready to update. Nothing was changed."
    return
  fi

  step "Backing up. The site goes away now"
  started=$SECONDS
  phase=backup
  back_up
  say "Saved in $backup"

  if [[ ! -e "$dir/backups/unfinished" ]]; then basename "$backup" > "$dir/backups/unfinished"; fi
  phase=update
  step "Starting $version"
  install_files
  step_spire
  compose --progress quiet up -d
  wait_until_healthy
  runs_version "$version" || die "Every service is healthy, but the control plane isn't $version. Does an override file set its image?"
  rm -f "$dir/backups/unfinished"
  phase=finished

  step "$version runs, and every service is healthy"
  say "The site was away for at most $((SECONDS - started)) seconds."
  say ""
  say "The backup is in $backup"
  say "It holds this deployment's secrets. Delete it once you don't need it. To go back with it:"
  say "  bash $backup/update.sh --go-back $backup"
  if [[ "$new_unseal_key" == true ]]; then
    say ""
    say "This version adds a key service. Copy KEY_SERVICE_UNSEAL_KEY from .env to a safe place outside this host:"
    say "without it, no backup of the key service can be read."
  fi
  say ""
  say "Next: update the agents on the Agents page. Those with automatic updates follow by themselves."
  if [[ -n "$spire_steps" ]]; then say "Then update spire-agent on every host: docs/deployment/agents.md, 'Upgrading spire-agent'."; fi
}

# --- The way back ---------------------------------------------------------------

go_back() {
  local info="$go_back_to/info" to before after service services path
  local -a others=()
  [[ -f "$info" ]] || die "$go_back_to is not a backup of an update."
  backup="$(cd "$go_back_to" && pwd -P)"
  info="$backup/info"
  value() { sed -n "s/^$1=//p" "$info"; }
  to="$(value version)"
  before="$(value commit_before)"
  after="$(value commit_after)"
  project="$(value project)"

  if [[ "$(value external_database)" == true && "$database_ready" != true ]]; then
    die "The database is outside this deployment. Stop the control plane, restore your own backup of it, and run this" \
      "again with --database-is-restored."
  fi
  if [[ -n "$before" ]]; then
    [[ -n "$checkout" ]] || die "$dir was a git checkout when it was updated, and isn't one now."
    case "$(git -C "$checkout" rev-parse HEAD)" in
      "$after" | "$before") ;;
      *) die "The checkout has moved since the update. Bring it back to $after first." ;;
    esac
    path="$(files_in_the_way "$before")"
    if [[ -n "$path" ]]; then
      die "You changed files that are different in $to. Nothing was done." "$(sed 's/^/  /' <<< "$path")" \
        "Put your changes away with 'git stash', then run this again. Make them in the files of $to afterwards."
    fi
  fi
  docker image inspect "$CONTROL_PLANE_IMAGE:$to" > /dev/null 2>&1 || docker pull --quiet "$CONTROL_PLANE_IMAGE:$to" > /dev/null \
    || die "The image of $to is gone."

  step "Stopping everything but the database"
  phase=back
  if [[ -f "$backup/database.dump" ]]; then compose --progress quiet up -d --wait --no-deps db; fi
  while IFS= read -r service; do
    if [[ -n "$service" && "$service" != db ]]; then others+=("$service"); fi
  done < <(containers ps -a --services)
  if [[ ${#others[@]} -gt 0 ]]; then containers --progress quiet stop "${others[@]}"; fi

  step "Restoring the data from before the update to $(value updated_to)"
  if [[ -f "$backup/database.dump" ]]; then
    # In case what was written since then is missed later. Not at a second try,
    # when the first may have got as far as dropping it.
    if [[ ! -e "$backup/database-replaced.dump" ]]; then
      if dump_database "$backup/database-replaced.partial"; then
        mv "$backup/database-replaced.partial" "$backup/database-replaced.dump"
        say "The data that this replaces is saved in $backup/database-replaced.dump"
      else
        say "The data that this replaces couldn't be saved. Going on without it."
      fi
    fi
    # shellcheck disable=SC2016 # Expanded in the container.
    containers exec -T db sh -c 'dropdb --force --if-exists -U "$POSTGRES_USER" --maintenance-db=postgres "$POSTGRES_DB" \
      && createdb -U "$POSTGRES_USER" --maintenance-db=postgres "$POSTGRES_DB"' < /dev/null
    # shellcheck disable=SC2016 # Expanded in the container.
    containers exec -T db sh -c 'pg_restore --exit-on-error -U "$POSTGRES_USER" -d "$POSTGRES_DB"' < "$backup/database.dump"
  fi
  if [[ -f "$backup/spire-server.tar" ]]; then restore_volume "$(value spire_volume)" "$backup/spire-server.tar"; fi
  if [[ -f "$backup/key-service.tar" ]]; then restore_volume "$(value key_service_volume)" "$backup/key-service.tar"; fi

  step "Starting $to"
  services="$(compose config --services)"
  if [[ -n "$before" ]]; then
    git -C "$checkout" reset --quiet --keep "$before"
  else
    cp -Rp "$backup/files/." "$dir/"
    if [[ -f "$backup/added" ]]; then
      while IFS= read -r path; do rm -f "${dir:?}/$path"; done < "$backup/added"
    fi
  fi
  # The rest of .env stays: secrets that the newer version added are no use to
  # this one, but needed again at the next update.
  set_env_value STRATO_VERSION "$to" "$dir/.env"
  remove_dropped_services "$services" "$(compose config --services)"
  compose --progress quiet up -d --force-recreate
  wait_until_healthy
  runs_version "$to" || die "Every service is healthy, but the control plane isn't $to."
  rm -f "$dir/backups/unfinished"
  step "$to runs again, and every service is healthy"
  say "What was changed in Strato since that backup is gone. If VMs were created since then, Strato no longer knows them."
}

main() {
  dir=""
  files=""
  version=""
  go_back_to=""
  check_only=false
  replace_files=false
  database_ready=false
  self="${BASH_SOURCE[0]:-}"
  work=""
  keep_work=false
  phase=check
  backup=""
  stopped=""
  local -a pass=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dir | --files | --go-back)
        [[ $# -ge 2 ]] || die "$1 needs a directory."
        case "$1" in
          --dir) dir="$2" ;;
          --files) files="$2" ;;
          --go-back) go_back_to="$2" ;;
        esac
        shift 2
        ;;
      --check) check_only=true; pass+=("$1"); shift ;;
      --replace-files) replace_files=true; pass+=("$1"); shift ;;
      --database-is-backed-up | --database-is-restored) database_ready=true; pass+=("$1"); shift ;;
      -h | --help)
        sed -n '3,33p' "$self" | sed 's/^# \{0,1\}//'
        exit 0
        ;;
      -*) die "Unknown option: $1 (see --help)" ;;
      *)
        [[ -z "$version" ]] || die "Only one version, please: $version or $1?"
        version="$1"
        shift
        ;;
    esac
  done

  # A backup lies in backups/ of its deployment.
  if [[ -z "$dir" && -n "$go_back_to" ]]; then dir="$go_back_to/../.."; fi
  if [[ -z "$dir" && -n "$self" && -f "$(dirname "$self")/docker-compose.yml" ]]; then dir="$(dirname "$self")"; fi
  dir="$(cd "${dir:-.}" && pwd -P)"
  [[ -f "$dir/docker-compose.yml" && -f "$dir/.env" ]] \
    || die "$dir is not a Strato deployment: it needs docker-compose.yml and .env. Use --dir."
  [[ -w "$dir/.env" ]] || die "You can't write to $dir/.env. Run this as the user who set the deployment up."
  docker compose version > /dev/null 2>&1 || die "This needs Docker with Compose."
  docker info > /dev/null 2>&1 || die "Docker isn't running, or you may not use it."

  # They would win over .env, which is where the versions are set.
  unset STRATO_VERSION SPIRE_VERSION
  trap finish EXIT
  find_checkout

  if [[ -n "$go_back_to" ]]; then
    go_back
    return
  fi

  work="$dir/.update"
  if [[ -z "$files" ]]; then
    resolve_version
    say "Fetching the files of $version"
    fetch_files
    # From here on, the new version knows best what it needs.
    trap - EXIT
    exec bash "$files/update.sh" --dir "$dir" --files "$files" ${pass[@]+"${pass[@]}"} "$version" < /dev/null
  fi
  files="$(cd "$files" && pwd -P)"
  [[ -n "$version" ]] || die "--files needs the version that the files are from."
  mkdir -p "$work"
  chmod 700 "$work"
  update
}

# Read as a whole before anything runs, because an update replaces this file.
main "$@"
exit
