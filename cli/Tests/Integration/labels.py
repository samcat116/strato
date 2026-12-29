"""Run python3 cli/Tests/Integration/labels.py cli/.build/debug/strato.

Check that every kind of resource can be labeled, annotated and found by both.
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

ID, PARENT = str(uuid.UUID(int=1)), str(uuid.UUID(int=2))
SETTLED = dict(converged=True, targetGeneration=1, observedGeneration=1)
SIZES = dict(environment="dev", size=1, sizeFormatted="1 GiB")

# The command, its arguments, the API's path and how it updates, and the rest of the resource.
RESOURCES = [
    ("vm", [ID], f"/api/vms/{ID}", "PUT",
     dict(description="", image="i", status="Running", cpu=1, maxCpu=1, memory=1, maxMemory=1, memoryFormatted="1",
          disk=1, diskFormatted="1", networkInterfaces=[], conditions=SETTLED)),
    ("vm snapshot", [PARENT, ID], f"/api/vms/{PARENT}/snapshots/{ID}", "PUT", dict(description="", status="ready")),
    ("sandbox", [ID], f"/api/sandboxes/{ID}", "PUT",
     dict(environment="dev", image="i", cpus=1, memory=1, env={}, envValuesHidden=False, status="Running",
          conditions=SETTLED)),
    ("sandbox snapshot", [PARENT, ID], f"/api/sandboxes/{PARENT}/snapshots/{ID}", "PUT", dict(status="ready")),
    ("volume", [ID], f"/api/volumes/{ID}", "PUT",
     dict(SIZES, description="", format="raw", volumeType="data", status="available", readonly=False,
          conditions=SETTLED, replicas=[], blockMode="direct")),
    ("volume snapshot", [PARENT, ID], f"/api/volumes/{PARENT}/snapshots/{ID}", "PUT",
     dict(SIZES, description="", status="available", exportDesired=False)),
    ("image", [ID, "--project", PARENT], f"/api/projects/{PARENT}/images/{ID}", "PUT",
     dict(description="", architecture="x86_64", status="ready", artifacts=[], compatibleHypervisors=[])),
    ("network", [ID], f"/api/networks/{ID}", "PUT",
     dict(subnet="10.0.0.0/24", projectId=PARENT, attachedInterfaceCount=0, dhcpEnabled=True, dnsServers=[],
          externalAccess=False, metadataEnabled=True, resolverEnabled=True, privateObjectStorage=False, siteId=PARENT, conditions=SETTLED)),
    ("load-balancer", [ID], f"/api/load-balancers/{ID}", "PUT",
     dict(projectId=PARENT, logicalNetworkId=PARENT, vip="10.0.0.9", protocol="tcp", desiredState="active",
          observedState="active", generation=1, observedGeneration=1, listeners=[], backends=[],
          healthCheck=dict(enabled=False, intervalSeconds=1, timeoutSeconds=1, successThreshold=1,
                           failureThreshold=1))),
    ("floating-ip", [ID], f"/api/floating-ips/{ID}", "PUT",
     dict(address="192.0.2.1", poolId=PARENT, projectId=PARENT)),
    ("bucket", [ID], f"/api/buckets/{ID}", "PUT",
     dict(projectId=PARENT, siteId=PARENT, endpoint="https://s3.example.com", objectLock=False, versioning=False,
          publicRead=False, status="ready", isEmptying=False)),
    ("security-group", [ID], f"/api/security-groups/{ID}", "PUT",
     dict(projectId=PARENT, isDefault=False, rules=[], attachmentCount=0, conditions=SETTLED)),
    ("dns zone", [ID], f"/api/dns-zones/{ID}", "PUT",
     dict(projectId=PARENT, networks=[], recordCount=0, inboundEnabled=False)),
    ("dns record", [PARENT, ID], f"/api/dns-zones/{PARENT}/records/{ID}", "PUT",
     dict(zoneId=PARENT, fqdn="www.x", type="A", value="192.0.2.1", ttl=300, view="internal")),
    ("service-account", [ID], f"/api/service-accounts/{ID}", "PATCH",
     dict(description="", projectId=PARENT, projectRoles=[])),
    ("project", [ID], f"/api/projects/{ID}", "PUT",
     dict(description="", path="/p", defaultEnvironment="dev", environments=["dev"])),
    ("folder", [PARENT, ID], f"/api/organizations/{PARENT}/ous/{ID}", "PUT",
     dict(description="", organizationId=PARENT, path="/f", depth=0)),
    ("group", [PARENT, ID], f"/api/organizations/{PARENT}/groups/{ID}", "PUT",
     dict(description="", organizationId=PARENT)),
    ("org", [ID], f"/api/organizations/{ID}", "PUT", dict(description="")),
    ("agent", [ID], f"/api/agents/{ID}", "PATCH",
     dict(hostname="h", version="1", status="online", administrativelyOffline=False, hypervisors=[],
          resources=dict(totalCPU=1, availableCPU=1, totalMemory=1, availableMemory=1, totalDisk=1, availableDisk=1,
                         physicalFreeDisk=1),
          sandboxCapable=False, sandboxNetworkingCapable=False, tpmCapable=False, resolverCapable=False,
          metadataServiceCapable=False, dependencyObservations=[], isOnline=True, updateAvailable=False,
          autoUpdate=False, siteId=PARENT)),
    ("site", [ID], f"/api/sites/{ID}", "PUT",
     dict(description="Rack 4", status="active", latitude=52.5, longitude=13.4, locationLabel="Berlin",
          regionCode="eu", networkControllerAgentId=PARENT)),
]

# A list of each kind, with the arguments it takes.
LISTS = [
    "vm list", f"vm snapshot list {ID}", "sandbox list", f"sandbox snapshot list {ID}", "volume list",
    f"volume snapshot list {ID}", f"volume snapshot list --project {ID}", f"image list --project {ID}",
    "network list", "load-balancer list", "floating-ip list", "bucket list", "security-group list", "dns zone list",
    f"dns record list {ID}", f"service-account list {ID}", "project list", f"org projects {ID}",
    f"folder projects {ID} {ID}", f"folder list {ID}", f"folder children {ID} {ID}", "org list", "org list-all",
    f"group list {ID}",
    "agent list", "site list",
]
PLAIN_LISTS = ("service-accounts", "groups", "projects", "ous", "organizations", "all")


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def handle_request(self):
        path, _, query = self.path.partition("?")
        params = urllib.parse.parse_qs(query, keep_blank_values=True)
        data = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        payload = json.loads(data) if data else None
        self.server.calls.append((self.command, path, params, payload))
        resource = self.server.resource
        if resource is None:
            limit, offset = int(params.get("limit", [0])[0]), int(params.get("offset", [0])[0])
            body = [] if path.rsplit("/", 1)[1] in PLAIN_LISTS else (
                dict(items=[], limit=limit) if "cursor" in params else
                dict(items=[], total=0, limit=limit, offset=offset))
        elif self.command == "GET" and "limit" in params:
            body = dict(items=[resource], total=1, limit=int(params["limit"][0]), offset=0)
        else:
            if payload:
                resource.update(payload)
            body = resource
        response = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response)

    do_GET = do_PATCH = do_PUT = do_POST = handle_request


def check(binary, server, home):
    config = home / "strato"
    config.mkdir()
    (config / "credentials.json").write_text(json.dumps({
        "default": {"accessToken": "fixture-token", "refreshToken": "fixture-refresh"}}))
    env = dict(os.environ, XDG_CONFIG_HOME=str(home), NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")

    def run(args, *, fails=False, output="json"):
        server.calls = []
        proc = subprocess.run(
            [binary, *args, "--server", f"http://127.0.0.1:{server.server_port}", "-o", output],
            capture_output=True, timeout=15, env=env, text=True)
        assert (proc.returncode != 0) == fails, (args, proc.stdout, proc.stderr)
        return proc.stderr if fails else json.loads(proc.stdout) if output == "json" else proc.stdout

    for command, target, path, method, rest in RESOURCES:
        before = dict(labels={"team": "web", "tier": "prod"}, annotations={"note": "old"})
        server.resource = dict(rest, id=ID, name="x", **before)
        labels = [*command.split(), "labels", *target]
        assert run(labels) == before, command

        # What didn't change isn't sent, and a site update keeps the site's settings.
        after = run([*labels, "--label", "team=db", "--remove-label", "tier"])
        assert after == dict(labels={"team": "db"}, annotations={"note": "old"}), (command, after)
        updates = [call for call in server.calls if call[0] != "GET"]
        kept = {k: v for k, v in rest.items() if k != "status"} if command == "site" else {}
        assert updates == [(method, path, {}, dict(kept, labels={"team": "db"}))], (command, updates)

        run([*labels, "--annotation", "owner=kim", "--remove-annotation", "note"])
        updates = [call[3] for call in server.calls if call[0] != "GET"]
        assert updates == [dict(kept, annotations={"owner": "kim"})], (command, updates)
        run([*labels, "--label", "team=db", "--remove-label", "tier"])
        assert all(call[0] == "GET" for call in server.calls), (command, server.calls)

        if "snapshot" not in command:
            table = run([*command.split(), "get", *target], output="table")
            assert "team" in table and "owner" in table, (command, table)
    print("PASS: labels and annotations of every kind of resource can be shown, set and removed")

    server.resource = dict(RESOURCES[0][4], id=ID, name="x")
    assert "doesn't support labels" in run(["vm", "labels", ID, "--label", "team=web"], fails=True)
    assert len(server.calls) == 1
    server.resource = dict(RESOURCES[-1][4], id=ID, name="x", labels={"rack": "4"})
    assert "doesn't support labels" in run(["site", "labels", ID, "--label", "team=web"], fails=True)
    assert len(server.calls) == 1
    for bad in [["--label", "team"], ["--label", "a=1", "--remove-label", "a"], ["--label", "a=1", "--label", "a=2"]]:
        run(["vm", "labels", ID, *bad], fails=True)
        assert not server.calls, bad
    print("PASS: older control planes and contradicting options are refused before anything is sent")

    server.resource = None
    filters = ["label:team=web", "!annotation:owner"]
    for command in LISTS:
        assert run([*command.split(), *(x for f in filters for x in ("--filter", f))]) == [], command
        assert server.calls and all(call[2]["filter"] == filters for call in server.calls), (command, server.calls)
        run(command.split())
        assert all("filter" not in call[2] for call in server.calls), (command, server.calls)
    print("PASS: every list can be filtered by labels and annotations")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as fixture:
        threading.Thread(target=fixture.serve_forever, daemon=True).start()
        try:
            check(sys.argv[1], fixture, pathlib.Path(directory))
        finally:
            fixture.shutdown()
