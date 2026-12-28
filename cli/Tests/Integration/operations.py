"""Operation receipts, wait deadlines and quota fields on a disposable loopback server.

Run python3 cli/Tests/Integration/operations.py cli/.build/debug/strato.
"""
import http.server
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import threading
import time
import uuid

ID, PROJECT, OP = [str(uuid.UUID(int=n)) for n in range(1, 4)]


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def handle_request(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        body = json.loads(raw) if raw and self.path != "/oauth/token" else None
        self.server.calls.append((self.command, self.path, body))
        status, response, *delay = self.server.answers.pop(0)
        if delay:
            time.sleep(delay[0])
        data = json.dumps(response).encode()
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            if not delay:
                raise

    do_GET = do_POST = do_PUT = do_PATCH = handle_request


def check(binary, server, home):
    directory = home / "strato"
    directory.mkdir()
    env = dict(os.environ, XDG_CONFIG_HOME=str(home), NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")

    def run(args, *answers, failed=False, expired=False, timeout=10, table=False):
        token = dict(accessToken="fixture", refreshToken="mock")
        if expired:
            token["expiresAt"] = "2020-01-01T00:00:00Z"
        (directory / "credentials.json").write_text(json.dumps({"default": token}))
        server.calls = []
        server.answers = list(answers)
        p = subprocess.run([binary, *args, "--server", f"http://127.0.0.1:{server.server_port}",
                            "-o", "table" if table else "json"], env=env,
                           capture_output=True, text=True, timeout=timeout)
        assert p.returncode == int(failed), (args, p.returncode, p.stdout, p.stderr)
        assert not server.answers and len(server.calls) == len(answers), (args, p.stderr, server.calls)
        return p

    wait = ["operation", "wait", OP]
    slow = (200, dict(access_token="new", refresh_token="mock2", expires_in=1200, token_type="Bearer"), 5)
    for proactive in [False, True]:
        replies = [slow] if proactive else [(401, dict(reason="expired")), slow]
        result = run(wait + ["--timeout", "0.5"], *replies, expired=proactive, failed=True, timeout=3)
        assert "Timed out" in result.stderr and server.calls[-1][1] == "/oauth/token", result
        assert "strato login" in result.stderr, result.stderr
    print("PASS: proactive and reactive refresh respect the wait deadline")

    failed = dict(id=OP, resourceKind="virtual_machine", resourceId=ID, kind="run", status="failed",
                  error="disconnected", result=dict(stdout="progress", stderr="incomplete", truncated=True))
    assert json.loads(run(wait, (200, failed), failed=True).stdout) == failed
    table = run(wait, (200, failed), failed=True, table=True).stdout
    assert all(value in table for value in ["progress", "incomplete", "disconnected", "truncated"])
    vm = dict(id=ID, name="worker", description="", image="disk", status="Running", cpu=2, maxCpu=4,
              memory=2048, maxMemory=2048, memoryFormatted="2 KiB", disk=4096, diskFormatted="4 KiB",
              networkInterfaces=[], conditions=dict(converged=False, targetGeneration=1, observedGeneration=0))
    result = run(["vm", "create", "worker", "--network", ID, "--image", ID, "--project", PROJECT],
                 (202, dict(resource=vm, mutationId=OP, targetGeneration=1)), (503, dict(reason="busy")), failed=True)
    assert OP in result.stderr and ID in result.stderr and "busy" in result.stderr and not result.stdout, result
    assert [call[0] for call in server.calls] == ["POST", "GET"]
    print("PASS: failed recorded commands keep output and accepted writes keep recovery IDs")

    limits = dict(maxVCPUs=4, maxMemoryGB=8, maxStorageGB=128, maxVMs=4, maxSandboxes=8,
                  maxNetworks=8, maxLoadBalancers=10)
    usage = dict(reservedVCPUs=0, reservedMemoryGB=0, reservedStorageGB=0, vmCount=0,
                 sandboxCount=0, networkCount=0, loadBalancerCount=2)
    utilization = dict(cpuPercent=0, memoryPercent=0, storagePercent=0, vmPercent=0, sandboxPercent=0,
                       loadBalancerPercent=20)
    quota = dict(id=ID, name="quota", entityType="project", entityId=PROJECT, isEnabled=True, limits=limits,
                 usage=usage, utilization=utilization)
    doc = home / "quota.json"
    for args, data in [(["project-create", PROJECT], dict(name="quota", **limits)),
                       (["update", ID], dict(maxLoadBalancers=10))]:
        doc.write_text(json.dumps(data))
        assert json.loads(run(["quota", *args, "--file", str(doc)], (200, quota)).stdout) == quota
        assert server.calls[0][2] == data
    counts = dict(vcpus=0, memoryGB=0, storageGB=0, vms=0, sandboxes=0, volumes=0, networks=0, loadBalancers=2)
    totals = dict(quotaId=ID, quotaName="quota", limits=limits, reserved=counts, actual=counts,
                  utilization=utilization, vmsByEnvironment={}, vmsByStatus={}, isEnabled=True)
    assert json.loads(run(["quota", "usage", ID], (200, totals)).stdout) == totals
    assert "max load balancers" in run(["quota", "get", ID], (200, quota), table=True).stdout
    print("PASS: load balancer quota edits, counts and utilization")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as home, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            check(sys.argv[1], server, pathlib.Path(home))
        finally:
            server.shutdown()
