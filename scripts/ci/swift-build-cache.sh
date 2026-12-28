#!/usr/bin/env bash
# Reuse a prebuilt SwiftPM .build folder in a fresh Claude cloud checkout, so the
# first `swift build --build-tests` compiles only what differs from main.
#
#   scripts/ci/swift-build-cache.sh restore [package...]   download and unpack
#   scripts/ci/swift-build-cache.sh pack <dir> [package...] archive after a build
#
# Packages default to `agent control-plane`. The Swift Build Cache workflow runs
# `pack` on main and publishes the result to the `swift-build-cache` prerelease.
#
# SwiftPM records absolute paths and file modification times. The archive is
# therefore only useful at the checkout and toolchain paths it was built with, and
# `restore` stops when either path or the Swift version differs. A fresh clone gives every
# file a new time, which would recompile all first-party code, so `pack` also
# records each tracked file's digest and time. `restore` puts the recorded time
# back only on files whose content still matches. Anything edited since keeps its
# newer time and is recompiled, so a stale archive costs time, never correctness.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
base_url="${SWIFT_BUILD_CACHE_URL:-https://github.com/samcat116/strato/releases/download/swift-build-cache}"
usage() { sed -n '2,8s/^# \{0,1\}//p' "$0" >&2; exit 64; }

# What must match between the machine that packed and the one that restores.
fingerprint() {
    printf '%s\n' "$root" "$(uname -m)" "$(readlink -f "$(command -v swift)")" "$(swift --version 2>/dev/null | head -n 1)"
}

pack() {
    local out=$1 package
    shift
    mkdir -p "$out"
    out="$(cd "$out" && pwd)"
    if [ -n "$(ls -A "$out")" ]; then
        echo "$out is not empty; give pack a new or empty directory." >&2
        exit 1
    fi
    cd "$root"
    fingerprint >"$out/fingerprint"
    git rev-parse HEAD >"$out/commit"
    python3 - "$out/inputs" <<'PY'
import hashlib, os, subprocess, sys
names = subprocess.check_output(["git", "ls-files", "-z"]).decode().split("\0")
with open(sys.argv[1], "w") as output:
    for name in names:
        if name and os.path.isfile(name) and not os.path.islink(name):
            with open(name, "rb") as source:
                digest = hashlib.sha256(source.read()).hexdigest()
            output.write(f"{digest} {os.stat(name).st_mtime_ns} {name}\n")
PY
    for package in "$@"; do
        # GitHub refuses release assets of 2 GiB or more, hence the parts.
        # The bare repository clones are left out: `checkouts` has what a build
        # reads, and SwiftPM's shared cache refills them.
        tar --format=posix --exclude="$package/.build/repositories" -cf - "$package/.build" |
            zstd -q -T0 -6 | split -b 1900M -d - "$out/$package.tar.zst."
    done
    (cd "$out" && sha256sum -- * >SHA256SUMS)
    ls -lh "$out"
}

restore() {
    local package wanted=()
    cd "$root"
    # Any .build is left alone, even one with no build in it yet: its dependency
    # checkouts can hold edits.
    for package in "$@"; do
        if [ -e "$package/.build" ]; then
            echo "$package/.build already exists; leaving it alone. Remove it first to restore." >&2
        elif [[ " ${wanted[*]} " != *" $package "* ]]; then
            wanted+=("$package")
        fi
    done
    [ "${#wanted[@]}" -gt 0 ] || exit 1
    work="$(mktemp -d)"
    # Unpacked beside the destination and moved into place once complete, so an
    # interrupted restore never leaves a partial .build.
    staging="$(mktemp -d "$root/.swift-build-cache.XXXXXX")"
    trap 'rm -rf "$work" "$staging"' EXIT
    # `--retry` covers server errors but not a connection dropped mid-transfer,
    # which is likely enough over a gigabyte. Continue from what already arrived.
    fetch() {
        local attempt status
        for attempt in 1 2 3 4 5; do
            status=0
            curl -fsSL --retry 3 -C - -o "$work/$1" "$base_url/$1" || status=$?
            # 22 is an HTTP error that `--retry` has already given up on.
            case "$status" in 0) return 0 ;; 22) break ;; esac
            echo "Download of $1 stopped (curl exit $status, attempt $attempt of 5)." >&2
            sleep "$attempt"
        done
        return "$status"
    }
    parts_of() { sed -n "s|^[0-9a-f]*  \($1\.tar\.zst\.[0-9]*\)\$|\1|p" "$work/SHA256SUMS" | sort; }
    fetch SHA256SUMS
    fetch fingerprint
    fetch inputs
    fetch commit
    if ! diff "$work/fingerprint" <(fingerprint) >&2; then
        echo "The published cache was built for another path, machine or Swift version; build normally." >&2
        exit 1
    fi
    # Download and check everything before unpacking anything, so a failure
    # leaves the checkout as it was rather than with some packages restored.
    local parts part
    for package in "${wanted[@]}"; do
        parts="$(parts_of "$package")"
        [ -n "$parts" ] || { echo "The published cache has no $package build." >&2; exit 1; }
        for part in $parts; do fetch "$part"; done
    done
    (cd "$work" && sha256sum --quiet --ignore-missing -c SHA256SUMS)
    for package in "${wanted[@]}"; do
        parts="$(parts_of "$package")"
        (cd "$work" && for part in $parts; do cat "$part"; rm "$part"; done) | zstd -qdc | tar -C "$staging" -xf -
        mv -T "$staging/$package/.build" "$package/.build"
        echo "Restored $package/.build"
    done
    python3 - "$work/inputs" <<'PY'
import hashlib, os, sys
kept = changed = 0
for line in open(sys.argv[1]):
    digest, modified, name = line.rstrip("\n").split(" ", 2)
    try:
        with open(name, "rb") as source:
            same = hashlib.sha256(source.read()).hexdigest() == digest
    except FileNotFoundError:
        continue
    if same:
        os.utime(name, ns=(int(modified), int(modified)))
        kept += 1
    else:
        changed += 1
print(f"{kept} files match the cached build, {changed} differ and will be recompiled")
PY
    echo "Cache built from main at $(cat "$work/commit")"
}

command="${1:-}"
[ $# -gt 0 ] && shift
case "$command" in
    pack)
        [ $# -gt 0 ] || usage
        out=$1
        shift
        [ $# -gt 0 ] || set -- agent control-plane
        pack "$out" "$@"
        ;;
    restore)
        [ $# -gt 0 ] || set -- agent control-plane
        restore "$@"
        ;;
    *) usage ;;
esac
