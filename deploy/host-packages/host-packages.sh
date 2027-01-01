#!/usr/bin/env bash
# Makes and publishes Strato's package source: an apt repository in a GitHub
# release, with the versions of host packages that this Strato was tested with.
#
#   host-packages.sh new <number>   Sign a new set from packages.txt
#   host-packages.sh build <dir>    Put the files of the signed set in <dir>
#   host-packages.sh publish        Make the GitHub release, unless it is there
#
# See README.md beside this file.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPOSITORY="${GITHUB_REPOSITORY:-samcat116/strato}"
UBUNTU=resolute
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

die() { echo "error: $*" >&2; exit 1; }

# The release's tag, such as host-packages-1.
current_set() { sed -n 's/^Suite: //p' "$here/InRelease"; }

# GitHub changes other characters in the names of a release's files.
asset_name() { printf '%s' "${1##*/}" | tr -c 'A-Za-z0-9._-' '.'; }

# download <dir>: the packages, each one checked against packages.txt
download() {
  local sum url requests=()
  while read -r sum url; do
    case "$sum" in '' | '#'*) continue ;; esac
    requests+=(--output "$1/$(asset_name "$url")" "$url")
    echo "$sum  $1/$(asset_name "$url")" >> "$work/sums"
  done < "$here/packages.txt"
  curl --parallel --fail-early -fsSL --retry 3 "${requests[@]}" || die "can't download every file in packages.txt"
  sha256sum --check --quiet "$work/sums" || die "these files aren't the ones that packages.txt names"
}

# check <dir>: whether the set in <dir> is the signed one, and complete
check() {
  local set file sum path
  set="$(current_set)"
  sed -n '/BEGIN PGP/,/END PGP/{s/^ //;s/^\.$//;p}' "$here/strato.sources" | gpg --batch --quiet --dearmor > "$work/key"
  gpgv --quiet --keyring "$work/key" --output "$work/Release" "$1/InRelease" 2> "$work/gpgv" \
    || { cat "$work/gpgv" >&2; die "strato.sources doesn't have the key that signed InRelease"; }
  grep -qF " $(sha256sum "$1/Packages" | cut -d' ' -f1) " "$work/Release" || die "InRelease doesn't name this Packages file"
  while read -r path sum; do
    file="$1/${path#"$set/"}"
    [ "$path" = "$set/${file##*/}" ] || die "Packages names $path, which isn't in $set"
    echo "$sum  $file" | sha256sum --check --quiet || die "$path isn't the file that Packages names"
  done < <(awk '/^Filename:/{path=$2} /^SHA256:/{sum=$2} /^$/{print path, sum; path=sum=""} END{if (path) print path, sum}' "$1/Packages")
  for file in "$1"/*.deb; do
    grep -qxF "Filename: $set/${file##*/}" "$1/Packages" || die "Packages doesn't name ${file##*/}"
  done
}

new() {
  local set="host-packages-$1" keys="$work/keys"
  [[ "$1" =~ ^[0-9]+$ ]] || die "the set needs a number"
  mkdir -p "$work/repo/$set" "$keys"
  chmod 700 "$keys"
  download "$work/repo/$set"
  (cd "$work/repo" && apt-ftparchive packages "$set") > "$here/Packages"
  mkdir "$work/release"
  cp "$here/Packages" "$work/release/"
  apt-ftparchive \
    -o APT::FTPArchive::Release::Origin=Strato -o APT::FTPArchive::Release::Label=Strato \
    -o "APT::FTPArchive::Release::Suite=$set" -o "APT::FTPArchive::Release::Codename=$UBUNTU" \
    -o "APT::FTPArchive::Release::Architectures=amd64 arm64" \
    release "$work/release" > "$work/Release"
  # The key signs this one file. It is gone when this script ends, so nobody can
  # sign another set that hosts would accept.
  export GNUPGHOME="$keys"
  gpg --batch --quiet --passphrase '' --quick-generate-key "Strato $set (one-time key)" ed25519 sign never
  gpg --batch --quiet --yes --clearsign --digest-algo SHA512 --output "$here/InRelease" "$work/Release"
  {
    sed '/^Suites:/,$d' "$here/strato.sources"
    echo "Suites: $set/"
    echo "Signed-By:"
    gpg --batch --armor --export | sed 's/^$/./; s/^/ /'
  } > "$work/sources"
  gpgconf --kill all
  cat "$work/sources" > "$here/strato.sources"
  unset GNUPGHOME
  cp "$here/Packages" "$here/InRelease" "$work/repo/$set/"
  check "$work/repo/$set"
  echo "$set is signed. Copy strato.sources to the places that README.md names."
}

build() {
  mkdir -p "$1"
  [ -z "$(ls -A "$1")" ] || die "$1 isn't empty"
  download "$1"
  cp "$here/Packages" "$here/InRelease" "$1/"
  check "$1"
}

publish() {
  local set url
  set="$(current_set)"
  if gh release view "$set" --repo "$REPOSITORY" --json isDraft --jq .isDraft 2> /dev/null | grep -qx false; then
    # A published set never changes: hosts have its address and key.
    gh release download "$set" --repo "$REPOSITORY" --pattern InRelease --dir "$work"
    cmp "$work/InRelease" "$here/InRelease" || die "$set is published with other contents. Make a set with a new number"
    echo "$set is published already"
    return
  fi
  build "$work/$set"
  # Hidden until all files are there. An interrupted run leaves a draft.
  gh release delete "$set" --repo "$REPOSITORY" --yes 2> /dev/null || true
  gh release create "$set" --repo "$REPOSITORY" --draft --prerelease --target "${GITHUB_SHA:-main}" \
    --title "Host packages ${set##*-}" --notes-file "$here/release-notes.md" "$work/$set"/*
  gh release edit "$set" --repo "$REPOSITORY" --draft=false --prerelease
  url="https://github.com/$REPOSITORY/releases/download/$set/InRelease"
  curl -fsSL --retry 5 --retry-all-errors "$url" | cmp - "$here/InRelease"
  echo "Published $set"
}

case "${1:-}" in
  new) [ $# -eq 2 ] || die "usage: $0 new <number>"; new "$2" ;;
  build) [ $# -eq 2 ] || die "usage: $0 build <dir>"; build "$2" ;;
  publish) publish ;;
  *) die "usage: $0 new <number> | build <dir> | publish" ;;
esac
