#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
test_root="$(mktemp -d)"
trap 'rm -rf "$test_root"' EXIT

cp "$repo_root/deploy/compose/setup.sh" "$test_root/setup.sh"
output="$(cd "$test_root" && bash ./setup.sh 2>&1)"

if [[ "$output" == *"command not found"* ]]; then
  printf 'not ok: setup executed text from the generated env template\n%s\n' "$output" >&2
  exit 1
fi

grep -Fq '# Image tag to deploy. `main` is rebuilt' "$test_root/.env"
grep -q '^STRATO_VERSION=main$' "$test_root/.env"
grep -Fxq 'SANDBOX_PREVIEW_ORIGIN=http://*.localhost' "$test_root/.env"

echo 'setup.sh: generated env comments remain literal and the image tag is intact'

# An install from before the key service gets its secrets without losing any.
grep -q '^KEY_SERVICE_UNSEAL_KEY=.' "$test_root/.env"
sed -i.bak '/^KEY_SERVICE_/d' "$test_root/.env"
before="$(cat "$test_root/.env")"
(cd "$test_root" && bash ./setup.sh >/dev/null 2>&1) || true
for secret in KEY_SERVICE_UNSEAL_KEY KEY_SERVICE_SECRET KEY_SERVICE_OPERATOR_PASSWORD; do
  [[ "$(grep -c "^$secret=." "$test_root/.env")" == 1 ]] || {
    printf 'not ok: setup.sh did not add %s to an existing .env\n' "$secret" >&2
    exit 1
  }
done
[[ "$(cat "$test_root/.env")" == "$before"* ]] || {
  echo 'not ok: setup.sh changed something else in an existing .env' >&2
  exit 1
}
[[ "$(find "$test_root/.env" -perm 600)" ]] || {
  echo 'not ok: .env is readable by others' >&2
  exit 1
}

echo 'setup.sh: an existing .env gains the key service secrets and nothing else changes'
