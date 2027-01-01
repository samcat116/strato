"""Run python3 cli/Tests/Integration/inventory.py cli/.build/debug/strato.

Verify option binding and generated HTTP requests with a loopback server.
"""
import http.server
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import threading
import urllib.parse
import uuid


SITE = str(uuid.UUID(int=10))
POLICY = dict(kind="burstable", cpuAllocationRatio=2, memoryAllocationRatio=2, cpuWeight=230,
              memoryHighPercent=90, hardLimitPolicy="guestAndBackend", maxCPUPressure10=8,
              maxMemoryPressure10=3, maxTelemetryAgeSeconds=45)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, body, status=200):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def site(self, policy):
        snapshot = dict(policy, classID=str(uuid.UUID(int=2)), siteID=SITE, revision=2)
        self.reply(dict(id=SITE, name="test", status="active", resourceClasses=[snapshot], labels={"key": "keep"}))

    def do_PUT(self):
        if self.path != f"/api/sites/{SITE}/burstable-policy":
            return self.send_error(404)
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.updates.append(request)
        if self.server.conflict:
            return self.reply(dict(reason="The burstable policy changed."), 409)
        self.site(request["policy"])

    def do_GET(self):
        if self.path == f"/api/sites/{SITE}":
            return self.site(POLICY)
        path, _, query = self.path.partition("?")
        params = dict(urllib.parse.parse_qsl(query, keep_blank_values=True))
        self.server.reads.append((path, params))
        limit, offset = int(params["limit"]), int(params.get("offset", params.get("cursor") or 0))
        if path == "/api/agents" and "cursor" in params:
            return self.reply(dict(items=[], limit=limit, **({"nextCursor": "200"} if offset == 0 else {})))
        if path != "/api/vms":
            return self.reply(dict(items=[], limit=limit, offset=offset, total=0))
        if self.server.fail_second_page and offset == 500:
            return self.reply(dict(reason="read failed"), 503)
        items = [
            dict(name=f"vm-{i}", description="", image="test", status="Running", cpu=1,
                 maxCpu=1, memory=1024, maxMemory=1024, memoryFormatted="1 KiB", disk=1024,
                 diskFormatted="1 KiB", networkInterfaces=[],
                 conditions=dict(converged=True, targetGeneration=1, observedGeneration=1))
            for i in range(offset, min(501, offset + limit))
        ]
        if "cursor" in params:
            return self.reply(dict(items=items, limit=limit, nextCursor="500" if offset == 0 else None))
        self.reply(dict(items=items, limit=limit, offset=offset, total=501))


def check(binary, server, directory):
    config = pathlib.Path(directory) / "strato"
    config.mkdir()
    (config / "credentials.json").write_text(json.dumps({
        "default": {"accessToken": "fixture-token", "refreshToken": "fixture-refresh"}}))
    env = dict(os.environ, XDG_CONFIG_HOME=directory)
    server.updates = []
    server.conflict = False
    server.reads = []
    server.fail_second_page = False

    def run(*args, succeeds=True):
        server.reads.clear()
        proc = subprocess.run([binary, *args, "--server", f"http://127.0.0.1:{server.server_port}", "-o", "json"],
                              env=env, capture_output=True, timeout=15)
        if succeeds:
            assert proc.returncode == 0, (args, proc.stderr)
            return json.loads(proc.stdout)
        assert proc.returncode != 0 and not proc.stdout, (args, proc.returncode, proc.stdout)

    run("resource-class", "configure", "--site", SITE, "--cpu-weight", "250")
    run("resource-class", "configure", "--site", SITE, "--cpu-weight", "230")
    assert len(server.updates) == 1, server.updates
    assert server.updates[0] == dict(expectedRevision=2, policy=dict(POLICY, cpuWeight=250))
    server.conflict = True
    run("resource-class", "configure", "--site", SITE, "--cpu-weight", "300", succeeds=False)
    assert len(server.updates) == 2 and server.updates[-1]["expectedRevision"] == 2
    print("PASS: partial resource class edits preserve other fields and do not retry conflicts")

    assert run("agent", "list", "--org", SITE) == []
    assert server.reads == [("/api/agents", dict(organization_id=SITE, limit="500", cursor=i)) for i in ["", "200"]]
    print("PASS: agent list follows a sparse continuation with the same scope")

    assert run("agent", "list", "--org", SITE, "--limit", "2", "--offset", "3") == []
    assert server.reads == [("/api/agents", dict(organization_id=SITE, limit="2", offset="3"))]
    print("PASS: bounded agent list preserves the offset contract")

    rows = run("vm", "list", "--org", SITE)
    assert [row["name"] for row in rows] == [f"vm-{i}" for i in range(501)]
    assert server.reads == [("/api/vms", dict(organization_id=SITE, limit="500", cursor=i)) for i in ["", "500"]]
    assert [row["name"] for row in run("vm", "list", "--limit", "2", "--offset", "3")] == ["vm-3", "vm-4"]
    assert server.reads == [("/api/vms", dict(limit="2", offset="3"))]
    server.fail_second_page = True
    run("vm", "list", succeeds=False)
    print("PASS: one complete JSON result or no partial stdout on pagination failure")

    for command, expected in [
        (["agent", "list", "--org", SITE], dict(organization_id=SITE)),
        (["sandbox", "list", "--org", SITE], dict(organization_id=SITE)),
        (["volume", "list", "--project", SITE, "--status", "attached", "--type", "data"],
         dict(project_id=SITE, status="attached", type="data")),
        (["network", "list", "--project", SITE], dict(project_id=SITE)),
        (["quota", "list", "--level", "folder"], dict(level="organizational_unit")),
        (["image", "list", "--project", SITE], {}),
        (["dns", "zone", "list", "--project", SITE], dict(project_id=SITE)),
        (["dns", "record", "list", SITE], {}),
        (["vm", "migrations", SITE], {}),
        (["sandbox", "snapshot", "list", SITE], {}),
    ]:
        assert run(*command, "--limit", "20", "--offset", "3") == []
        assert len(server.reads) == 1 and server.reads[0][1] == dict(expected, limit="20", offset="3"), server.reads
    print("PASS: explicit list bounds and filters")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as home, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as fixture:
        threading.Thread(target=fixture.serve_forever, daemon=True).start()
        try:
            check(sys.argv[1], fixture, home)
        finally:
            fixture.shutdown()
