"""Run with python3 cli/Tests/Integration/command_regressions.py cli/.build/debug/strato.

Exercise argument parsing, HTTP requests, output and exit status against loopback.
"""
import http.server
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import uuid


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def respond(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.server.requests.append((self.command, self.path, json.loads(body) if body else None))
        if not self.server.responses:
            self.send_error(500, "Unexpected extra request")
            return
        status, value, *delay = self.server.responses.pop(0)
        if delay:
            time.sleep(delay[0])
        data = json.dumps(value).encode() if value is not None else b""
        try:
            self.send_response(status)
            if data:
                self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            if not delay:
                raise

    do_GET = do_POST = do_PUT = do_DELETE = respond


def check(binary, home, server):
    directory = Path(home) / "strato"
    directory.mkdir()
    (directory / "credentials.json").write_text(json.dumps({
        "default": {"accessToken": "fixture-token", "refreshToken": "fixture-refresh"}
    }))
    env = dict(os.environ, XDG_CONFIG_HOME=home, NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")
    url = f"http://127.0.0.1:{server.server_port}"
    first, second = str(uuid.uuid4()), str(uuid.uuid4())

    def run(args, *responses, error=None, timeout=10):
        server.requests = []
        server.responses = list(responses)
        p = subprocess.run([binary, *args, "--server", url, "-o", "json"], env=env,
                           capture_output=True, text=True, timeout=timeout)
        assert not server.responses, (args, p.stderr, server.requests)
        assert len(server.requests) == len(responses), (args, server.requests)
        if error:
            assert p.returncode > 0 and error in p.stderr, (args, p.returncode, p.stderr)
            return p.stderr
        assert p.returncode == 0, (args, p.stderr)
        return json.loads(p.stdout)

    for args, expected in [
        (["network", "delete", first], {"id": first}),
        (["project", "delete", first], {"id": first}),
        (["image", "delete", first, "--project", second], {"id": first, "projectId": second}),
        (["dns", "zone", "delete", first], {"id": first}),
        (["dns", "zone", "detach", first, "--network", second], {"zoneId": first, "networkId": second}),
        (["dns", "record", "delete", first, second], {"zoneId": first, "id": second}),
    ]:
        assert run(args, (204, None)) == expected
        assert server.requests[0][0] == "DELETE"
    print("PASS: all six 204 responses produce JSON")

    create = ["vm", "create", "web", "--image", first, "--project", second]
    run(create, error="--network")
    run(create + ["--network", first, "--network-name", "other"], error="--network")
    refusal = (400, {"reason": "fixture rejection"})
    run(create + ["--network-name", "internal", "--security-group", first], refusal, error="fixture rejection")
    body = server.requests[0][2]
    assert body["networkName"] == "internal" and body["securityGroupIds"] == [first]
    nics = [{"networkId": first}, {"networkName": "other", "mtu": 1500}]
    path = Path(home) / "nics.json"
    path.write_text(json.dumps(nics))
    run(create + ["--network-interfaces", str(path)], refusal, error="fixture rejection")
    body = server.requests[0][2]
    assert body["networkInterfaces"] == nics and "networkId" not in body and "securityGroupIds" not in body
    print("PASS: VM network selection and ordered NICs")

    wait = ["operation", "wait", first, "--timeout"]
    run(wait + ["nan"], error="--timeout")
    pending = dict(id=first, resourceId=second, resourceKind="virtual_machine", kind="boot", status="pending")
    run(wait + ["0.2"], (200, pending), error="Timed out")
    run(wait + ["0.2"], (200, dict(pending, status="succeeded"), 5), error="Timed out", timeout=3)
    migration = dict(id=second, vmId=first, sourceAgentId=first, targetAgentId=second, status="running")
    detail = run(["vm", "migrate", first], (202, migration), (404, {"reason": "missing"}), error="missing")
    assert second in detail and [call[0] for call in server.requests] == ["POST", "GET"]
    print("PASS: operation timeouts and migration tracking")

    network = dict(id=first, name="net", subnet="10.0.0.0/24", projectId=second, attachedInterfaceCount=0,
                   dhcpEnabled=True, dnsServers=[], externalAccess=True, metadataEnabled=True,
                   resolverEnabled=True, privateObjectStorage=False, siteId=first,
                   conditions=dict(converged=True, targetGeneration=1, observedGeneration=1))
    net_create = ["network", "create", "net", "--project", second, "--site", first, "--subnet", network["subnet"]]
    run(net_create + ["--no-ipv6", "--subnet6", "fd00::/64"], error="--no-ipv6")
    run(net_create + ["--subnet6", "fd00::/64", "--gateway6", "fd00::1", "--no-external-access"], (200, network))
    body = server.requests[0][2]
    assert body["subnet6"] == "fd00::/64" and body["gateway6"] == "fd00::1" and body["externalAccess"] is False
    six = {key: value for key, value in network.items() if key != "subnet"} | dict(subnet6="fd12::/64")
    plain = net_create[:-2]
    run(plain + ["--no-ipv6"], error="--subnet")
    run(plain + ["--gateway", "10.0.0.1"], error="--subnet")
    run(plain, (200, six))
    assert "subnet" not in server.requests[0][2] and "ipv6Enabled" not in server.requests[0][2]
    assert "subnet" not in run(["network", "get", first], (200, six))
    update = ["network", "update", first]
    run(update + ["--clear-dns-servers", "--dns-server", "192.0.2.1"], error="--clear-dns-servers")
    run(update + ["--clear-dns-servers", "--no-dhcp", "--lease-time", "600"], (200, network))
    assert server.requests[0][2] == {"dhcpEnabled": False, "leaseTime": 600, "dnsServers": []}
    run(update + ["--no-ipv6"], (200, network))
    assert server.requests[0][2] == {"ipv6Enabled": False}
    zone = dict(id=first, name="example.test", projectId=second, networks=[], recordCount=1, inboundEnabled=False)
    run(["dns", "zone", "update", first, "--description", "internal"], (200, zone))
    assert server.requests[0][2] == {"description": "internal"}
    record = dict(id=second, zoneId=first, name="www", fqdn="www.example.test", type="A",
                  value="192.0.2.5", ttl=300, view="both")
    assert run(["dns", "record", "get", first, second], (200, record)) == record
    run(["dns", "record", "update", first, second, "--view", "Internal", "--ttl", "120"], (200, record))
    assert server.requests[0][2] == {"view": "internal", "ttl": 120}
    print("PASS: network options and DNS get/update")

    server.shutdown()
    server.server_close()
    run(["vm", "list"], error="Network error")
    print("PASS: connection refusal remains a network error")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as root, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as fixture:
        threading.Thread(target=fixture.serve_forever, daemon=True).start()
        check(str(Path(sys.argv[1]).resolve()), root, fixture)
