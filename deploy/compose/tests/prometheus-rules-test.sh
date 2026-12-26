#!/usr/bin/env bash
# Tests the alert rules, then starts the Compose Prometheus and proxy and sends
# them a metric the way the control plane does. Needs Docker, curl and jq.
#
#   bash deploy/compose/tests/prometheus-rules-test.sh
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
compose_dir="$repo_root/deploy/compose"
rules="$compose_dir/prometheus/strato.rules.yml"
project="strato-prometheus-test-$$"

export POSTGRES_PASSWORD=test VALKEY_PASSWORD=test CONTROL_PLANE_URL=http://localhost
export WEBAUTHN_RELYING_PARTY_ID=localhost WEBAUTHN_RELYING_PARTY_ORIGIN=http://localhost
export KEY_SERVICE_UNSEAL_KEY=test KEY_SERVICE_SECRET=test KEY_SERVICE_OPERATOR_PASSWORD=test
export STRATO_HOSTNAME=localhost
# Any free port, so that the test runs beside a real deployment.
export HTTP_PORT=0

compose() {
  docker compose -p "$project" --env-file /dev/null --profile dns -f "$compose_dir/docker-compose.yml" "$@"
}

cleanup() { compose down --volumes >/dev/null 2>&1 || true; }
trap cleanup EXIT

fail() {
  echo "not ok: $1" >&2
  compose logs prometheus proxy >&2 || true
  exit 1
}

config="$(compose config --format json)"
image="$(jq -er '.services.prometheus.image' <<<"$config")"

promtool() {
  docker run --rm --entrypoint promtool \
    -v "$compose_dir/prometheus:/rules:ro" -v "$compose_dir/tests/prometheus:/tests:ro" "$image" "$@"
}

promtool check rules --lint=all --lint-fatal /rules/strato.rules.yml
promtool test rules /tests/strato.rules.test.yml

# An alert on a metric that nothing exports never fires, and nobody notices.
# Two names are put together from a prefix, so the source has only their end.
while read -r metric; do
  grep -rqE "\"(${metric}|\\\\\\(prefix\\)${metric#strato_agent})\"" "$repo_root/control-plane/Sources/App" \
    || fail "$metric is in the alert rules, but the control plane doesn't export it"
done < <(grep -v '^ *#' "$rules" | grep -oE '\b(strato|control_plane)_[a-z0-9_]+' | sort -u)

# And the runbook has a section for every alert.
while read -r section; do
  grep -qxF "### $section" "$repo_root/docs/deployment/observability.md" \
    || fail "docs/deployment/observability.md has no section '$section'"
done < <(sed -n 's/^ *runbook: //p' "$rules" | sort -u)

echo "strato.rules.yml: the rules are valid, use real metrics and have a runbook"

for service in control-plane dns-exporter; do
  jq -e --arg service "$service" '.services[$service].environment
    | .OTEL_METRICS_ENABLED == "true"
      and .OTEL_EXPORTER_OTLP_PROTOCOL == "http/protobuf"
      and .OTEL_EXPORTER_OTLP_ENDPOINT == "http://proxy:4318"' <<<"$config" >/dev/null \
    || fail "$service doesn't send its metrics to the proxy by default"
done

compose up -d --no-deps prometheus proxy >/dev/null 2>&1 || fail "prometheus and proxy didn't start"

# Neither port is published. The Prometheus image has only busybox wget, the
# proxy's has curl.
in_proxy() { compose exec -T proxy "$@"; }
query() { compose exec -T prometheus wget -qO- "http://localhost:9090/api/v1/$1"; }

for _ in $(seq 30); do
  query rules >/dev/null 2>&1 && in_proxy curl -s -o /dev/null http://proxy:4318/ && break
  sleep 1
done

loaded="$(query rules | jq '[.data.groups[].rules[] | select(.type == "alerting")] | length')"
[[ "$loaded" == "$(grep -c '^ *- alert:' "$rules")" ]] || fail "Prometheus loaded $loaded alert rules"
echo "docker-compose.yml: Prometheus loads every alert rule"

now="$(date +%s)000000000"
response="$(jq -nc --arg now "$now" '{resourceMetrics: [{
    resource: {attributes: [{key: "service.name", value: {stringValue: "strato-control-plane"}}]},
    scopeMetrics: [{metrics: [{name: "strato_agent_up", gauge: {dataPoints: [
      {timeUnixNano: $now, asDouble: 1, attributes: [{key: "agent", value: {stringValue: "test"}}]}]}}]}]}]}' \
  | in_proxy curl -sS -o /dev/null -w '%{http_code} %{content_type}' --max-time 10 \
    -H 'Content-Type: application/json' --data-binary @- http://proxy:4318/v1/metrics)"
[[ "$response" == "200 application/x-protobuf" ]] || fail "an export got '$response'"

labels="$(query 'query?query=strato_agent_up' | jq -c '.data.result[0].metric')"
[[ "$labels" == '{"__name__":"strato_agent_up","agent":"test","job":"strato-control-plane"}' ]] \
  || fail "the exported metric became '$labels'"
echo "docker-compose.yml: metrics sent to the proxy reach Prometheus"
