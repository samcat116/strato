#!/usr/bin/env bash
# Start a new, empty control plane for a simulated fleet. Removes the previous one.
#   up.sh <STRATO_VERSION> <number of agents to enroll> [sites]
# Agents are enrolled by SQL, because the API for it needs a SPIRE server.
set -euo pipefail
cd "$(dirname "$0")"
export STRATO_VERSION="$1"; count="$2"; sites="${3:-1}"
mkdir -p state/certs state/files state/bin
echo "STRATO_VERSION=$STRATO_VERSION" >.env

if [[ "$(cat state/bin/version 2>/dev/null)" != "$STRATO_VERSION" ]]; then
  curl -fsSL "https://github.com/samcat116/strato/releases/download/$STRATO_VERSION/strato-agent-linux-x86_64.tar.gz" | tar -xzf - -C state/bin
  echo "$STRATO_VERSION" >state/bin/version
fi
[[ -s state/files/disk.img ]] || head -c 1048576 /dev/zero >state/files/disk.img
python3 -I "$PWD/certs.py" state/certs "$count"

docker compose --profile bootstrap down --volumes --remove-orphans
docker compose up --detach --wait --wait-timeout 300 control-plane envoy files fleet
docker compose run --rm --no-TTY bootstrap >/dev/null
token="st_$(openssl rand -hex 32)"
( umask 077; echo "$token" >state/token )
docker compose exec --no-TTY db psql --quiet --no-psqlrc -v ON_ERROR_STOP=1 -U strato -d strato <<SQL
CREATE EXTENSION pg_stat_statements;
INSERT INTO cli_sessions (id, user_id, client_name, restriction_actions, access_token_hash,
    access_token_prefix, access_token_expires_at, refresh_token_hash, refresh_token_expires_at)
SELECT gen_random_uuid(), id, 'scale tests', '{*}', '$(printf %s "$token" | sha256sum | cut -d' ' -f1)',
    'st_scaletes', now() + interval '3 days', '$(openssl rand -hex 32)', now() + interval '3 days'
FROM users WHERE username = 'admin';
SQL
python3 -I "$PWD/seed_sites.py" "$sites"
docker compose exec --no-TTY db psql --no-psqlrc -v ON_ERROR_STOP=1 -U strato -d strato <<SQL
WITH s AS (SELECT id, organization_id, row_number() OVER (ORDER BY created_at, id) - 1 AS k, count(*) OVER () AS n FROM sites)
INSERT INTO agent_enrollments (id, agent_name, trust_domain, spiffe_id, is_used, site_id, organization_id, expires_at)
SELECT gen_random_uuid(), 'sim-' || lpad(i::text, 5, '0'), 'strato.local', 'spiffe://strato.local/agent/sim-' || lpad(i::text, 5, '0'),
    false, s.id, s.organization_id, now() + interval '3 days'
FROM generate_series(1, $count) i JOIN s ON s.k = (i - 1) % s.n;
SQL
