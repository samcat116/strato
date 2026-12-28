#!/usr/bin/env bash
# CI and local entry point after installing the pinned tools.
#
#   check-agent-protocol.sh                       # frozen v1 baseline only
#   check-agent-protocol.sh <commit>              # also compare with a Git revision
#   check-agent-protocol.sh --against-dir <tree>  # also compare with an exported tree
#
# <tree> holds buf.yaml and shared/proto from the revision to compare with. The
# Dagger check passes one so that its result depends on the base schemas alone,
# not on repository history.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
base='' base_dir=''
case "$#:${1:-}" in
    0:) ;;
    2:--against-dir) base_dir="$(cd "$2" && pwd)" ;;
    1:--*) echo "Usage: $0 [<commit> | --against-dir <tree>]" >&2; exit 2 ;;
    1:?*) base="$1" ;;
    *) echo "Usage: $0 [<commit> | --against-dir <tree>]" >&2; exit 2 ;;
esac
cd "$root"
bash -n scripts/protocol/agent-protocol.sh scripts/protocol/check-agent-protocol.sh scripts/protocol/install-agent-protocol-tools.sh
swift format lint --strict --recursive tests/agent-protocol-peers/Package.swift tests/agent-protocol-peers/Sources \
    tests/agent-protocol-peers/Tests
python3 scripts/tests/test_agent_protocol_accessors.py
bash scripts/protocol/agent-protocol.sh check
if [[ -n "$base_dir" ]]; then
    if [[ ! -f "$base_dir/shared/proto/strato/agent/v1/workload.proto" ]]; then
        echo "$base_dir has no workload schema; refusing to skip compatibility" >&2
        exit 1
    fi
    "${STRATO_BUF:-buf}" breaking --against "$base_dir"
elif [[ -n "$base" ]]; then
    git rev-parse --verify "$base^{commit}" >/dev/null
    if git cat-file -e "$base:shared/proto/strato/agent/v1/workload.proto" 2>/dev/null; then
        "${STRATO_BUF:-buf}" breaking --against ".git#ref=$base"
    elif git cat-file -e "$base:shared/proto/baseline.binpb" 2>/dev/null; then
        echo 'Target branch contains a baseline but no workload schema; refusing to skip compatibility' >&2
        exit 1
    else
        echo 'Initial Protobuf cutover: target branch has no workload schema; frozen v1 baseline checked above.'
    fi
fi
swift test --package-path tests/agent-protocol-peers -j 4
swift test --package-path shared -j 4 --force-resolved-versions --filter 'AgentProtocolCompatibilityTests|AgentProtobuf'
