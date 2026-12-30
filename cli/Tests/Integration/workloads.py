"""Exercise workload and management commands with a disposable loopback control plane.

Run from the repository root with python3 cli/Tests/Integration/workloads.py cli/.build/debug/strato.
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
import urllib.parse
import uuid

ID, PROJECT, NETWORK, OP = [str(uuid.UUID(int=n)) for n in range(1, 5)]
CONDITIONS = dict(converged=True, targetGeneration=1, observedGeneration=1)
VM = dict(id=ID, name="worker", description="", image="disk", status="Running", cpu=2, maxCpu=4,
          memory=2 << 30, maxMemory=4 << 30, memoryFormatted="2 GiB", disk=10 << 30, diskFormatted="10 GiB",
          networkInterfaces=[], conditions=CONDITIONS)
SANDBOX = dict(id=ID, name="job", image="example", environment="test", cpus=1, memory=2048,
               env={}, envValuesHidden=False, status="Running", conditions=CONDITIONS)
EVENT = dict(timestamp=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), message="done", labels={"stream": "stdout"})


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def handle_request(self):
        path, _, query = self.path.partition("?")
        data = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.server.calls.append((self.command, path, dict(urllib.parse.parse_qsl(query)),
                                  json.loads(data) if data else None))
        index = len(self.server.calls) - 1
        status, body = self.server.responses[index] if index < len(self.server.responses) else (
            400, {"reason": "unexpected extra request"})
        self.send_response(status)
        if isinstance(body, bytes):
            self.send_header("Content-Type", "application/octet-stream")
        elif body is not None:
            self.send_header("Content-Type", "application/json")
            body = json.dumps(body).encode()
        self.send_header("Content-Length", str(len(body or b"")))
        self.end_headers()
        if body:
            self.wfile.write(body)

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = handle_request


def check(binary, server, home):
    config = home / "strato"
    config.mkdir()
    (config / "config.toml").write_text(
        f'current-context = "test"\n[contexts.test]\nserver = "http://127.0.0.1:{server.server_port}"\n'
        f'project = "{PROJECT}"\n')
    (config / "credentials.json").write_text(json.dumps({
        "test": {"accessToken": "fixture-token", "refreshToken": "fixture-refresh"}}))
    env = dict(os.environ, XDG_CONFIG_HOME=str(home), NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")

    def run(args, response=None, status=200, *, invalid=False, table=False, followups=(), error=None):
        server.responses = [(status, response), *followups]
        server.calls = []
        args = list(args)
        if not table:
            index = args.index("--") if "--" in args else len(args)
            args[index:index] = ["-o", "json"]
        result = subprocess.run([binary, *args], capture_output=True, timeout=20, env=env)
        if error:
            assert result.returncode and error in result.stderr.decode(), (args, result, server.calls)
        if invalid:
            assert result.returncode and not server.calls, (args, result, server.calls)
            return
        assert len(server.calls) == len(server.responses), (args, result, server.calls)
        if error:
            return
        assert result.returncode == 0, (args, result, server.calls)
        return result.stdout.decode() if table else json.loads(result.stdout)

    def accepted(resource):
        return dict(resource=resource, targetGeneration=1, mutationId=OP)

    user_data = home / "cloud-init"
    user_data.write_text("#cloud-config\n")
    result = run(["vm", "create", "worker", "--image", ID, "--pool", PROJECT, "--network", NETWORK,
                  "--cpu", "2", "--max-cpu", "4", "--user-data-file", str(user_data), "--hypervisor", "qemu",
                  "--no-metadata", "--metadata-source", "iso", "--no-wait"], accepted(VM), 202)
    assert result == dict(operationId=OP, resourceId=ID), result
    body = server.calls[0][3]
    assert body["poolId"] == PROJECT and body["maxCpu"] == 4 and body["userData"] == user_data.read_text()
    assert body["metadataEnabled"] is False and body["hypervisorType"] == "qemu" and body["metadataSource"] == "iso"
    nics = home / "interfaces.json"
    nics.write_text(json.dumps([dict(networkId=NETWORK), dict(networkName="other", securityGroupIDs=[ID])]))
    run(["vm", "create", "worker", "--image", ID, "--network-interfaces", str(nics)],
        invalid=True, error="networkInterfaces[1].securityGroupIDs")

    update = ["vm", "update", ID]
    put = ("PUT", f"/api/vms/{ID}", {})
    poll = ("GET", f"/api/operations/{OP}", {}, None)
    resize = update + ["--cpu", "3"]
    assert run(resize, dict(VM, status="Shutdown", cpu=3))["cpu"] == 3
    assert server.calls == [(*put, {"cpu": 3})]
    assert run(resize + ["--no-wait"], accepted(VM), 202) == dict(operationId=OP, resourceId=ID)
    assert server.calls == [(*put, {"cpu": 3})]
    operation = dict(id=OP, kind="resize", resourceKind="virtual_machine", resourceId=ID, status="succeeded")
    assert run(resize, accepted(VM), 202, followups=[(200, operation)]) == operation
    assert server.calls == [(*put, {"cpu": 3}), poll]
    failed = dict(operation, status="failed", error="resize refused")
    run(resize, accepted(VM), 202, followups=[(200, failed)], error=failed["error"])
    assert server.calls == [(*put, {"cpu": 3}), poll]

    run(update + ["--clear-balloon-target"], accepted(VM), 202, followups=[(200, operation)])
    assert server.calls == [(*put, {"balloonTarget": None}), poll]
    run(update + ["--clear-balloon-target", "--name", "new"], VM)
    assert server.calls == [(*put, {"name": "new", "balloonTarget": None})]
    run(update + ["--balloon-target", "134217728", "--no-wait"], accepted(VM), 202)
    assert server.calls == [(*put, {"balloonTarget": 134217728})]
    run(update + ["--balloon-target", "134217728", "--clear-balloon-target"],
        invalid=True, error="cannot be combined")
    run(update + ["--no-wait"], invalid=True, error="Specify at least one setting")
    receipt = run(["vm", "interfaces", "attach", ID, "--network-name", "private", "--no-wait"], accepted(VM), 202)
    assert receipt == dict(operationId=OP, resourceId=ID), receipt
    assert server.calls == [("POST", f"/api/vms/{ID}/interfaces", {}, {"networkName": "private"})]
    metadata = home / "metadata.json"
    for patch in [{"annotations": {}}, {"sshAuthorizedKeys": []}, {"annotations": {}, "sshAuthorizedKeys": []}]:
        metadata.write_text(json.dumps(patch))
        run(["vm", "metadata", ID, "--file", str(metadata)], VM)
        assert server.calls == [("PATCH", f"/api/vms/{ID}", {}, patch)]
    session = dict(sessionId=OP, actorType="user", actorId=PROJECT, userId=PROJECT, username="test",
                   attachedAt=EVENT["timestamp"], lastActivityAt=EVENT["timestamp"],
                   terminationRequested=False)
    assert run(["vm", "sessions", "list", ID], [session]) == [session]
    assert server.calls == [("GET", f"/api/vms/{ID}/exec-sessions", {}, None)]
    assert run(["vm", "sessions", "terminate", ID, OP], status=202) == dict(vmId=ID, sessionId=OP)
    assert server.calls == [("POST", f"/api/vms/{ID}/exec-sessions/{OP}/terminate", {}, None)]
    assert run(["vm", "operations", ID], []) == []
    vm_uuid = "abcdefff-abcd-1234-bcde-123456789abc"
    for spelling in [vm_uuid, vm_uuid.upper()]:
        assert run(["vm", "logs", spelling], [EVENT]) == EVENT
        assert server.calls[0][1] == f"/api/vms/{vm_uuid.upper()}/logs"
    run(["vm", "logs", "bad-id"], invalid=True, error="Expected a VM UUID")
    print("PASS: VM creation, resize, balloon targets, interfaces, metadata, sessions, history and logs")

    run(["sandbox", "create", "job", "--network-name", "private", "--security-group", NETWORK,
         "--env", "KEY=a=b", "--entrypoint", "/bin/sh", "--image", "example", "--workdir", "/work",
         "--no-wait", "--", "-c", "echo hello"], accepted(SANDBOX), 202)
    body = server.calls[0][3]
    assert body == dict(projectId=PROJECT, name="job", image="example", env={"KEY": "a=b"},
                        entrypoint=["/bin/sh"], cmd=["-c", "echo hello"], workingDir="/work",
                        networkName="private", securityGroupIds=[NETWORK]), body
    run(["sandbox", "create", "job", "--image", "example", "--security-group", NETWORK], invalid=True)
    run(["sandbox", "update", ID, "--ttl", "300"], SANDBOX)
    assert server.calls[0][3] == {"ttlSeconds": 300}
    run(["sandbox", "logs", ID, "--source", "exec", "--session", OP], [EVENT])
    assert server.calls[0][2]["source"] == "exec" and server.calls[0][2]["sessionId"] == OP
    run(["sandbox", "logs", ID, "--session", OP], invalid=True)
    receipt = run(["sandbox", "snapshot", "restore", ID, OP, "--no-wait"], accepted(SANDBOX), 202)
    assert receipt == dict(operationId=OP, resourceId=ID), receipt
    assert server.calls[0][1] == f"/api/sandboxes/{ID}/snapshots/{OP}/restore"
    target = home / "artifact"
    run(["sandbox", "snapshot", "download", ID, OP, "config", "--file", str(target)], b"artifact")
    assert target.read_bytes() == b"artifact"
    run(["sandbox", "snapshot", "download", ID, OP, "config", "--file", str(target)], invalid=True)
    print("PASS: sandbox process, network, logs, TTL, restore and download")

    page = dict(items=[], total=0, limit=500, offset=0)
    zones = ["dns", "zone", "list"]
    run(zones + ["--project", "typo"], invalid=True, error="Expected a UUID")
    config_file = config / "config.toml"
    settings = config_file.read_text()
    config_file.write_text(settings.replace(PROJECT, "invalid-default"))
    try:
        run(zones, invalid=True, error="Expected a UUID")
        run(zones + ["--project", PROJECT], page)
        assert server.calls[0][2]["project_id"] == PROJECT
    finally:
        config_file.write_text(settings)
    print("PASS: DNS zone filters validate explicit project and context defaults")
    for family, endpoint in [("site", "sites"), ("load-balancer", "load-balancers"),
                             ("security-group", "security-groups"), ("floating-ip", "floating-ips"),
                             ("storage-device", "storage-devices")]:
        assert run([family, "list"], page) == []
        assert server.calls[0][1] == "/api/" + endpoint
    site = dict(id=ID, name="test", status="active", labels={})
    assert "test" in run(["site", "get", ID], site, table=True)
    request = home / "group.json"
    request.write_text(json.dumps(dict(name="web", projectId=PROJECT)))
    group = dict(id=ID, name="web", projectId=PROJECT, isDefault=False, rules=[], attachmentCount=0,
                 conditions=CONDITIONS)
    assert run(["security-group", "create", "--file", str(request)], group) == group
    assert server.calls[0][3] == json.loads(request.read_text())
    request.write_text(json.dumps(dict(name="web", projectId=PROJECT, surprisingField=1)))
    run(["security-group", "create", "--file", str(request)], invalid=True)
    request.write_text(json.dumps(dict(healthCheck=dict(enabled=True, intervalSeconds=5, timeoutSeconds=1,
                                                        successThreshold=1, failureThreshold=3, typo=1))))
    run(["load-balancer", "update", ID, "--file", str(request)], invalid=True)
    assert run(["role", "list", "--owner-type", "project", "--owner", PROJECT], {"roles": []}) == {"roles": []}
    assert server.calls[0][2] == {"ownerType": "project", "ownerId": PROJECT}
    assert run(["audit", "org", PROJECT], dict(events=[], total=0, limit=500, offset=0)) == []
    assert run(["quota", "delete", ID], status=204)["quotaID"] == ID
    assert run(["agent", "resume", ID], status=204)["agentId"] == ID
    assert run(["agent", "cordon", ID], status=204)["agentId"] == ID
    assert run(["agent", "uncordon", ID], status=204)["agentId"] == ID
    drain = dict(agentId=ID, cordoned=True, status="running", workloads=[
        dict(kind="virtual_machine", id=PROJECT, name="web", outcome="moving", migrationId=ID),
        dict(kind="sandbox", id=ID, outcome="stays", reason="Sandboxes cannot move to another host.")])
    assert run(["agent", "drain", ID, "--yes"], drain, 202) == drain
    assert run(["agent", "drain-status", ID], drain) == drain
    assert run(["agent", "stop-drain", ID], drain) == drain
    report = dict(disconnectConfirmed=False, message="Disconnect unconfirmed")
    assert run(["agent", "force-offline", ID], report, 202) == dict(agentId=ID, **report)
    assert run(["agent", "deregister", ID], status=204)["disconnectConfirmed"] is True
    assert run(["org", "switch", ID]) == dict(organizationId=ID)
    print("PASS: management pagination, JSON requests, IAM, audit and acknowledgments")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            check(str(pathlib.Path(sys.argv[1]).resolve()), server, pathlib.Path(directory))
        finally:
            server.shutdown()
