"""Check management command validation, actual request bodies and pagination.

Run python3 cli/Tests/Integration/management.py cli/.build/debug/strato.
"""
import datetime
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

ORG, USER, ROLE, SITE = [str(uuid.UUID(int=i)) for i in range(1, 5)]
EVENTS = [dict(id=str(uuid.UUID(int=i)), eventType="update", adminBypass=False) for i in range(501, 0, -1)]


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def handle_request(self):
        path, _, query = self.path.partition("?")
        params = dict(urllib.parse.parse_qsl(query))
        data = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        payload = json.loads(data) if data else None
        self.server.calls.append((self.command, path, params, payload))
        status, body = self.server.response
        if path.endswith("/audit-events"):
            offset, limit = int(params["offset"]), int(params["limit"])
            # A read creates a newer audit event. A stable time window excludes it.
            events = EVENTS
            if offset and (not params.get("to") or params["to"] != self.server.calls[0][2].get("to")):
                events = [dict(id=SITE, eventType="read", adminBypass=True), *events]
            body = dict(events=events[offset:offset + limit], total=len(events), limit=limit, offset=offset)
        elif path.endswith(("/uplink", "/uplink-addresses")):
            if self.command == "PUT":
                self.server.settings = payload
            body = dict(body, **self.server.settings)
        elif path.startswith("/api/policies") and getattr(self.server, "policies", None):
            status, body = self.policies(path)
        response = json.dumps(body).encode() if body is not None else b""
        self.send_response(status)
        if response:
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response)

    def policies(self, path):
        policy = self.server.policies
        if path.endswith("/lookup"):
            return 200, dict(who=[], where=policy["where"])
        if path.endswith("/plan"):
            return 200, self.server.plan
        if path.endswith("/apply"):
            # Agreed to this plan, or it isn't applied.
            return (200, self.server.plan) if self.server.calls[-1][3]["fingerprint"] == self.server.plan[
                "fingerprint"] else (409, dict(error=True, reason="Make a new plan"))
        if path.endswith("/export"):
            return 200, self.server.export
        if path.endswith("/detach"):
            return 200, dict(policy, origin="manual", canChange=True, canDetach=False)
        if path.endswith("/preview"):
            return 200, dict(actions=policy["permissions"], affected=[], hiddenAffected=0)
        if self.command == "DELETE":
            return 204, None
        if self.command == "GET" and path == "/api/policies":
            return 200, dict(items=[policy], total=1, limit=50, offset=0)
        return 201 if self.command == "POST" else 200, policy

    do_GET = do_POST = do_PATCH = do_PUT = do_DELETE = handle_request


def check(binary, server, home):
    config = home / "strato"
    config.mkdir()
    (config / "credentials.json").write_text(json.dumps({
        "default": {"accessToken": "fixture-token", "refreshToken": "fixture-refresh"}}))
    env = dict(os.environ, XDG_CONFIG_HOME=str(home), NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")
    document = home / "request.json"

    def run(args, reply=None, status=200, *, body=None, invalid=False, table=False, count=1, code=0):
        server.response, server.calls = (status, reply), []
        options = ["--server", f"http://127.0.0.1:{server.server_port}"]
        if not table:
            options += ["-o", "json"]
        if body is not None:
            document.write_text(body if isinstance(body, str) else json.dumps(body))
            options += ["--file", str(document)]
        proc = subprocess.run([binary, *args, *options], capture_output=True, timeout=15, env=env)
        if invalid:
            assert proc.returncode and not proc.stdout and not server.calls, (proc, server.calls)
            return
        assert proc.returncode == code and len(server.calls) == count, (proc, server.calls)
        if body is not None:
            expected = dict(body) if isinstance(body, dict) else body
            if args[:2] == ["folder", "create"] and expected.get("parentOuId") is None:
                expected.pop("parentOuId", None)
            assert server.calls[0][3] == expected, (body, server.calls)
        return proc.stdout.decode() if table else json.loads(proc.stdout)

    update = ["site", "update", SITE]
    for data in [{}, {"status": "active"}]:
        run(update, body=data, invalid=True)
    run(update + ["--replace"], dict(id=SITE, name="test", status="active", labels={}), body={"status": "active"})
    print("PASS: site updates require explicit replacement")

    for verb, args, base, status in [
        ("POST", ["org", "member-add", ORG], {"userEmail": "sam@example.invalid"}, 201),
        ("PATCH", ["org", "member-update", ORG, USER], {}, 200),
    ]:
        for bad in [{"rol": None}, {"role": None, "rol": None}, {"role": "typo"}]:
            run(args, body=dict(base, **bad), invalid=True)
        duplicate = json.dumps(dict(base, role=ROLE))[:-1] + ', "role": null}'
        run(args, body=duplicate, invalid=True)
        run(args, {"ceilings": []}, status, body=dict(base, role=ROLE))
        assert server.calls[0][0] == verb
    run(args, body={}, invalid=True)
    run(args, {"ceilings": []}, body={"role": None})
    invite = ["org", "member-add", ORG]
    run(invite, body=dict(userEmail="sam@example.invalid", access="owner"), invalid=True)
    for access in [{}, {"access": "editor"}]:
        run(invite, {"ceilings": []}, 201, body=dict(userEmail="sam@example.invalid", **access))
    move = ["folder", "move", ORG, USER]
    folder = dict(name="child", description="", organizationId=ORG, path="/child", depth=0)
    for bad in [{}, {"newParentOuID": None}, {"newParentOuId": None, "other": None}]:
        run(move, body=bad, invalid=True)
    run(move, body='{"newParentOuId":"' + ROLE + '","newParentOuId":null}', invalid=True)
    for destination in [None, ROLE]:
        run(move, folder, body={"newParentOuId": destination})
    for verb, field in [("child-create", "parentOuId"), ("project-create", "organizationalUnitId")]:
        run(["folder", verb, ORG, USER], body={"name": "demo", "description": "", field: ROLE}, invalid=True)
    run(["folder", "create", ORG], folder, body=dict(name="child", description="", parentOuId=None))
    print("PASS: explicit nullable roles and parent folder IDs, omitted keys and typos")

    for operation, ipv4, ipv6, extra in [
        ("addresses-update", {"cidr": "192.0.2.16/28"}, {"cidr6": "2001:db8::/112"}, {"addresses": []}),
        ("uplink-update", {"type": "lan", "gateway": "192.0.2.1/24"}, {"gateway6": "2001:db8::1/64"},
         dict(staticRoutes=[], hosts=[], projectGateways=[], warnings=[])),
    ]:
        args = ["site", operation, SITE]
        both = dict(ipv4, **ipv6)
        server.settings = both
        for bad in [None, {}, ipv4, ipv6]:
            run(args, extra, body=bad, invalid=True)
        run(args + ["--clear"], extra, body=both, invalid=True)
        run(args + ["--clear-ipv6"], extra, body=both, invalid=True)
        run(args + ["--clear", "--clear-ipv6"], extra, invalid=True)
        assert server.settings == both
        run(args + ["--clear-ipv6"], extra, body=ipv4)
        assert server.settings == ipv4
        run(args, extra, body=both)
        assert server.settings == both
        run(args + ["--clear"], extra)
        assert server.settings == {}
    pool = ["floating-ip", "pool-update", ROLE]
    response = dict(id=ROLE, name="pool", siteId=SITE, cidr="192.0.2.0/24", allocatedCount=0)
    gateway = dict(siteId=SITE, gateway="192.0.2.1")
    run(pool, body=dict(siteId=SITE), invalid=True)
    run(pool + ["--clear-gateway"], body=gateway, invalid=True)
    run(pool, response, body=gateway)
    run(pool + ["--clear-gateway"], response, body=dict(siteId=SITE))
    print("PASS: full dual-stack replacements and explicit removal of ranges, uplinks and gateways")

    for command in ["custom-policy", "role"]:
        run([command, "list", "--owner-type", "platform", "--owner", ORG], invalid=True)
        for owner in ["organization", "project"]:
            reply = {"roles" if command == "role" else "policies": []}
            run([command, "list", "--owner-type", owner, "--owner", ORG], reply)
            assert server.calls[0][2] == dict(ownerType=owner, ownerId=ORG)
    for kind in ["project", "vm_snapshot", "user"]:
        args = ["--node-type", kind, "--node", ORG]
        node = dict(type=kind, id=ORG)
        run(["guardrail", "list", *args, "--effective"], dict(node=node, guardrails=[]))
        assert server.calls[0][2] == dict(nodeType=kind, nodeId=ORG, effective="true")
        run(["role", "bindable", *args], dict(node=node, ancestors=[], roles=[]))
        assert server.calls[0][2] == dict(nodeType=kind, nodeId=ORG)

    # Policies take names. A mistake in the options is found before any request.
    create = ["policy", "create", "p", "--org", ORG, "--where", "project/billing"]
    for bad in [
        ["--allow", "viewer", "--block", "vm:delete", "--who", "vm/web-1"], ["--who", "vm/web-1"],
        ["--allow", "viewer"], ["--block", "vm:delete", "--who", "everyone", "--who", "vm/web-1"],
        ["--allow", "viewer", "--who", "vm/web-1", "--until", "soon"],
    ]:
        run(create + bad, invalid=True)
    run(["policy", "update", "p", "--until", "3d", "--no-until"], invalid=True)
    run(["policy", "list", "--who", "vm/web-1", "--where", "project/billing"], invalid=True)
    policy = dict(
        id=ROLE, organizationId=ORG, name="p", effect="block", permissions=["vm:delete"], everyone=True, who=[],
        **{"except": [], "where": [dict(type="project", id=SITE, name="billing")]}, hiddenPlaces=0, ended=False,
        origin="manual", canChange=True, canDetach=False, revision=3)
    server.policies = policy
    block = ["--block", "vm:delete", "--who", "everyone", "--until", "2027-01-31T18:00:00Z"]
    assert run(create + block, status=201, count=2)["id"] == ROLE
    assert server.calls[0][3] == dict(organizationId=ORG, who=[], where=["project/billing"])
    assert server.calls[1][3] == dict(
        name="p", effect="block", permissions=["vm:delete"], everyone=True, who=[],
        **{"except": [], "where": [dict(type="project", id=SITE)]}, until="2027-01-31T18:00:00Z"), server.calls[1]
    run(create + block + ["--dry-run"], count=2)
    assert [call[1] for call in server.calls] == ["/api/policies/lookup", "/api/policies/preview"]
    # A change names the revision it saw. What is left out stays, and an end can go.
    run(["policy", "update", ROLE, "--no-until", "--description", "why"], count=2)
    assert server.calls[1][3] == dict(revision=3, description="why", until=None), server.calls[1]
    run(["policy", "delete", "p", "--org", ORG], count=2)
    assert server.calls[1][:3] == ("DELETE", f"/api/policies/{ROLE}", dict(revision="3"))
    assert "p" in run(["policy", "list", "--org", ORG], table=True)
    print("PASS: policies by name, dry runs, revisions and options that contradict each other")

    # A folder of files is one set. Leaving a file out of it removes its policy.
    folder = home / "infra"
    folder.mkdir()
    scope = [str(folder), "--org", ORG]
    run(["policy", "plan", *scope], invalid=True)
    (folder / "bad.yaml").write_text("name: bad\nallows: [viewer]\n")
    run(["policy", "plan", *scope], invalid=True)
    (folder / "bad.yaml").unlink()
    file = {"name": "p", "effect": "block", "permissions": ["vm:delete"], "everyone": True,
            "where": ["project/billing"]}
    server.export = dict(policies=[file], skipped=[dict(name="q", reason="It has ended")])
    run(["policy", "export", *scope])
    assert [path.name for path in folder.iterdir()] == ["p.yaml"]
    server.plan = dict(set="infra", fingerprint="abc", unchanged=1, changes=[], access=[], moreAccess=0)
    run(["policy", "plan", *scope])
    assert server.calls[0][:2] == ("POST", "/api/policies/plan")
    assert server.calls[0][3] == dict(organizationId=ORG, set="infra", policies=[file]), server.calls
    server.plan["changes"] = [dict(name="p", kind="add", fields=[dict(field="block", before=[], after=["vm:delete"])])]
    run(["policy", "plan", *scope, "--set", "other"], code=2)
    assert server.calls[0][3]["set"] == "other"
    run(["policy", "apply", *scope, "--yes"], count=2)
    assert server.calls[1][:2] == ("POST", "/api/policies/apply") and server.calls[1][3]["fingerprint"] == "abc"
    run(["policy", "apply", *scope, "--expect", "abc"], count=2)
    # Without someone to ask, or with another plan than the expected one, nothing is applied.
    run(["policy", "apply", *scope], code=1)
    run(["policy", "apply", *scope, "--expect", "abd"], code=1)
    assert run(["policy", "detach", ROLE], count=2)["origin"] == "manual"
    server.policies = None
    print("PASS: policy files, exit codes of a plan, and applying only what was agreed to")

    question = dict(action="project:read", node=dict(type="project", id=ORG))
    principals = [dict(type="service_account", id=USER), dict(type="workload", id=SITE)]
    for principal in principals:
        body = dict(checks=[dict(question, key="can_read")], principal=principal)
        assert run(["iam", "check"], {"results": {"can_read": True}}, body=body)["results"]["can_read"]
    entries = [dict(principal=p, source="binding", role=ROLE, principalDisabled=False, principalExternalToOrg=False)
               for p in principals]
    report = dict(question, ancestors=[question["node"]], principals=entries, openToAllAuthenticatedUsers=False,
                  authoredPolicies=[], authoredPolicyCaveat=False, ceilings=[])
    assert run(["iam", "who-can"], report, body=question) == report
    print("PASS: IAM service account and workload principals in checks and reverse lookups")
    for verb in ["attach", "detach"]:
        args = ["security-group", verb, ROLE]
        run(args, body={}, invalid=True)
        run(args, body=dict(vmId=USER, sandboxId=SITE), invalid=True)
        for target in ["vmId", "sandboxId"]:
            run(args, status=204, body={target: USER})
    print("PASS: supported owners, inherited guardrails and security group attachment targets")

    node = dict(type="project", id=ORG)
    owner = dict(ownerType="project", ownerId=ORG, cedarText="hidden")
    scope = ["--owner-type", "project", "--owner", ORG]
    for command, key, args, fields in [
        ("role", "roles", scope, dict(owner, actions=[], managed=False)),
        ("custom-policy", "policies", scope, dict(owner, effect="permit", enabled=True)),
        ("guardrail", "guardrails", ["--node-type", "project", "--node", ORG],
         dict(node=node, effect="forbid", actions=[], principalMatch=dict(kind="any"),
              resourceMatch=dict(kind="any"), shape="all", authored=False, enabled=True)),
    ]:
        reply = {key: [dict(fields, id=ROLE, name="alpha"), dict(fields, id=USER, name="beta")]}
        if command == "guardrail":
            reply["node"] = node
        table = run([command, "list", *args], reply, table=True)
        assert "cedarText" not in table and "{" not in table, table
        assert len([line for line in table.splitlines() if "alpha" in line or "beta" in line]) == 2, table
    EVENTS[0].update(userID=USER, resourceID=ROLE, method="GET", path="/test", status=200, username="alice")
    fraction = "2025-02-28T09:12:15.789123Z"
    for args in [["audit", "list"], ["audit", "org", ORG]]:
        for option in ["--from", "--to"]:
            for bad in ["yesterday", "2025-02-29T02:00:00Z", fraction+"x", "NaN", "inf"]:
                run(args + [option, bad], invalid=True)
        run(args + ["--from", fraction, "--to", "1000"], invalid=True)
        table = run(args + ["--limit", "1"], table=True)
        assert USER in table and ROLE in table, table
        assert run(args, count=2) == EVENTS
        windows = [call[2]["to"] for call in server.calls]
        assert windows[0] == windows[1]
        datetime.datetime.fromisoformat(windows[0].replace("Z", "+00:00"))
        assert run(args + ["--from", "1000", "--to", fraction, "--limit", "2"]) == EVENTS[:2]
        assert server.calls[0][2]["from"] == "1000" and server.calls[0][2]["to"] == fraction
    print("PASS: audit filters validated before HTTP and pagination excludes new audit reads")

    args = ["iam", "decisions"]
    row = dict(id=ROLE, subject="user/one", action="vm:read", decision="allow", determiningPolicies=[],
               credentialID=ORG, credentialType="cli_session", cedarErrors="example", createdAt="2025-02-28T09:12:15Z")
    table = run(args + ["--before", fraction], [row], table=True)
    assert server.calls[0][2]["before"] == fraction
    assert all(word in table.lower() for word in ("subject", "action", "decision", "user/one", "vm:read", "allow"))
    assert run(args + ["--before-id", ROLE], [dict(row, id=USER)])[0]["id"] == USER
    assert server.calls[0][2] == {"beforeId": ROLE}
    for bad in [["--before", "bad"], ["--before-id", "bad"], ["--before-id", ROLE, "--before", fraction]]:
        run(args + bad, invalid=True)
    print("PASS: fractional IAM filters, same-second cursor and decision columns")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as fixture:
        threading.Thread(target=fixture.serve_forever, daemon=True).start()
        try:
            check(sys.argv[1], fixture, pathlib.Path(directory))
        finally:
            fixture.shutdown()
