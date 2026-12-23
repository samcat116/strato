#!/usr/bin/env bash
# Runs the Envoy health check against stand-ins for Envoy's admin interface and
# the control plane.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
healthcheck="$repo_root/deploy/compose/spiffe/envoy-healthcheck.sh"
work_dir="$(mktemp -d)"
server_pid=""

cleanup() {
  [[ -z "$server_pid" ]] || kill "$server_pid" 2>/dev/null || true
  rm -rf "$work_dir"
}
trap cleanup EXIT

# Serves both on free ports. Each line of $work_dir/responses is
# "<admin|cp> <path> <status> <body>"; a path that is not listed gets a 404.
python3 - "$work_dir" <<'PY' &
import http.server, pathlib, sys, threading

work = pathlib.Path(sys.argv[1])

def handler(role):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def do_GET(self):
            status, body = 404, ""
            for line in (work / "responses").read_text().splitlines():
                name, path, code, text = line.split(" ", 3)
                if (name, path) == (role, self.path):
                    status, body = int(code), text
            self.send_response(status)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body.encode())
        def log_message(self, *args):
            pass
    return Handler

servers = {role: http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler(role)) for role in ("admin", "cp")}
for server in servers.values():
    threading.Thread(target=server.serve_forever).start()
(work / "ports.tmp").write_text(" ".join(str(servers[role].server_port) for role in ("admin", "cp")))
(work / "ports.tmp").rename(work / "ports")
PY
server_pid=$!

for _ in $(seq 1 50); do [[ -f "$work_dir/ports" ]] && break; sleep 0.1; done
read -r admin_port cp_port < <(cat "$work_dir/ports"; echo)

certificate='{"certificates":[{"cert_chain":[{"subject_alt_names":[{"uri":"spiffe://strato.local/control-plane"}]}]}]}'

# expect <name> <expected exit code> <expected output> [control-plane port]
expect() {
  local name="$1" code="$2" output="$3" port="${4:-$cp_port}" actual_code=0 actual
  actual="$(ENVOY_ADMIN_PORT="$admin_port" CONTROL_PLANE_PORT="$port" bash "$healthcheck" 2>&1)" || actual_code=$?
  if [[ "$actual_code" != "$code" || "$actual" != "$output" ]]; then
    printf 'not ok: %s: exit %s, output %q\n' "$name" "$actual_code" "$actual" >&2
    exit 1
  fi
  echo "ok: $name"
}

printf '%s\n' "admin /ready 200 LIVE" "admin /certs 200 $certificate" "cp /health/live 200 {}" > "$work_dir/responses"
expect 'an agent could connect' 0 ''
# Port 1 on loopback refuses, like a namespace that the control plane is not in.
expect 'the control plane is in another namespace' 1 'Envoy cannot reach the control plane' 1

printf '%s\n' "admin /ready 200 LIVE" 'admin /certs 200 {"certificates":[]}' "cp /health/live 200 {}" > "$work_dir/responses"
expect 'live, but SPIRE has issued no certificate' 1 'Envoy has no certificate from SPIRE yet'

printf '%s\n' "admin /ready 503 PRE_INITIALIZING" "admin /certs 200 $certificate" "cp /health/live 200 {}" > "$work_dir/responses"
expect 'Envoy is still starting' 1 'Envoy is not ready'

printf '%s\n' "admin /ready 200 LIVE" "admin /certs 200 $certificate" "cp /health/live 503 {}" > "$work_dir/responses"
expect 'the control plane answers with an error' 1 'The control plane does not answer Envoy'
