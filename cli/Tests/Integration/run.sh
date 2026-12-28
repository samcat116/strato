#!/usr/bin/env bash
set -euo pipefail
for suite in "$(dirname "$0")"/*.py; do
    echo "Running $suite"
    python3 "$suite" "${1:?Pass the path to the strato executable}"
done
