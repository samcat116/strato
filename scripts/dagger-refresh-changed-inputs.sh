#!/bin/sh
# Run a command against a persistent Swift build cache whose sources arrive
# with fixed modification times.
#
#   dagger-refresh-changed-inputs.sh <record-file> <command> [arguments...]
#
# Dagger checks copy the workspace into the container with every file's
# modification time set to the same fixed value, but mount `.build` from a
# cache volume that the previous run left behind, possibly for another branch.
# SwiftPM decides what to recompile from modification times, so a file whose
# content changed but whose time did not is skipped. The build then links
# objects compiled from the old source: it fails with undefined symbols when
# the edited file defines something new, and passes against stale code when it
# does not.
#
# Before running the command, this script gives a fresh modification time to
# every input file whose content differs from the last successful run.
# Unchanged files keep the fixed time that the cache already recorded, so they
# stay cached. The content record lives in the cache volume next to the
# objects it describes. It only advances after the command succeeds, so after
# a failed run the next run touches the same files again. A cache with no
# record touches every file once, which also repairs a cache that is already
# stale.
#
# INPUT_ROOT (default /work) is the tree that is hashed; directories named
# `.build` are skipped.
set -eu

if [ "$#" -lt 2 ]; then
    echo "usage: $0 <record-file> <command> [arguments...]" >&2
    exit 64
fi

record=$1
shift
root=${INPUT_ROOT:-/work}
pending="$record.pending"

mkdir -p "$(dirname "$record")"
(cd "$root" && find . -name .build -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum) >"$pending"
[ -f "$record" ] || : >"$record"

# Lines the last successful run did not have are new or edited files.
# `sha256sum` prints a 64-character digest and two spaces before the path.
changed=$(grep -cvxF -f "$record" "$pending" || true)
grep -vxF -f "$record" "$pending" | cut -c67- | (cd "$root" && while IFS= read -r path; do touch -- "$path"; done)
echo "dagger-refresh-changed-inputs: $changed new or edited input file(s) since the last successful run"

"$@"
mv "$pending" "$record"
