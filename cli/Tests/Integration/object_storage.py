"""Run python3 cli/Tests/Integration/object_storage.py cli/.build/debug/strato.

Check the requests of the bucket, access key and object storage commands.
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

PROJECT, SITE, BUCKET, KEY = [str(uuid.UUID(int=i)) for i in range(1, 5)]
SPACE = f"/api/projects/{PROJECT}/object-storage/{SITE}"
AT_SITE = ["--site", SITE]
ENDPOINT = "https://s3.example.com"


def bucket(**more):
    return dict(dict(id=BUCKET, name="assets", projectId=PROJECT, siteId=SITE, endpoint=ENDPOINT, objectLock=False,
                     versioning=False, publicRead=False, status="ready", isEmptying=False), **more)


def key(**more):
    return dict(dict(id=KEY, name="backup", projectId=PROJECT, siteId=SITE, endpoint=ENDPOINT, access="read",
                     buckets=[dict(id=BUCKET, name="assets")], accessKeyId="STKEY", status="pending"), **more)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def handle_request(self):
        path, _, query = self.path.partition("?")
        data = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.server.calls.append(
            (self.command, path, dict(urllib.parse.parse_qsl(query)), json.loads(data) if data else None))
        status, body = self.server.answers.pop(0)
        body = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        if body:
            self.send_header("Content-Type", "application/json")
        if status != 204:
            self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_POST = do_PUT = do_DELETE = handle_request


def check(binary, server, directory):
    config = directory / "strato"
    config.mkdir()
    (config / "config.toml").write_text(
        f'current-context = "test"\n[contexts.test]\nserver = "http://127.0.0.1:{server.server_port}"\n'
        f'project = "{PROJECT}"\n')
    (config / "credentials.json").write_text(json.dumps({"test": dict(accessToken="fixture", refreshToken="test")}))
    env = dict(os.environ, XDG_CONFIG_HOME=str(directory))

    def run(args, *answers, fails=None, table=False):
        """The output, and the only or last request."""
        server.calls, server.answers = [], list(answers)
        p = subprocess.run([binary, *args, "-o", "table" if table else "json"], env=env, capture_output=True,
                           text=True, timeout=30)
        assert not server.answers, (args, server.answers, p.stderr)
        if fails is not None:
            assert p.returncode > 0 and fails in p.stderr, (args, p.stdout, p.stderr)
            return None, server.calls
        assert p.returncode == 0, (args, p.stderr)
        return p.stdout if table else json.loads(p.stdout), server.calls

    out, calls = run(["bucket", "create", "assets", *AT_SITE, "--versioning", "--expiration-days", "30",
                      "--label", "tier=web"], (200, bucket(status="pending")), (200, bucket()))
    assert out["status"] == "ready"
    assert calls == [
        ("POST", "/api/buckets", {}, dict(name="assets", projectId=PROJECT, siteId=SITE, versioning=True,
                                          expirationDays=30, labels=dict(tier="web"))),
        ("GET", f"/api/buckets/{BUCKET}", {}, None)]
    out, _ = run(["bucket", "create", "assets", *AT_SITE, "--no-wait"], (200, bucket(status="pending")))
    assert out["status"] == "pending"
    run(["bucket", "create", "assets", *AT_SITE], (200, bucket(status="error", lastError="No such account")),
        fails="No such account")
    _, calls = run(["bucket", "update", BUCKET, "--no-public-read", "--expiration-days", "0"], (200, bucket()))
    assert calls == [("PUT", f"/api/buckets/{BUCKET}", {}, dict(publicRead=False, expirationDays=0))]
    assert run(["bucket", "update", BUCKET], fails="at least one")[1] == []
    print("PASS: creating and changing buckets, with and without waiting")

    _, calls = run(["bucket", "empty", BUCKET, "--confirm", "other"], (200, bucket()), fails="Nothing was deleted")
    assert [call[0] for call in calls] == ["GET"]
    _, calls = run(["bucket", "empty", BUCKET, "--confirm", "assets"], (200, bucket()), (202, bucket(isEmptying=True)))
    assert calls[1][:2] == ("POST", f"/api/buckets/{BUCKET}/empty")
    _, calls = run(["bucket", "delete", BUCKET], (202, bucket(status="deleting")))
    assert calls[0][:2] == ("DELETE", f"/api/buckets/{BUCKET}")
    print("PASS: emptying takes the bucket's name")

    secret = "S3CRET"
    out, calls = run(["bucket", "key", "create", "backup", *AT_SITE, "--bucket", BUCKET, "--write",
                      "--expires-at", "2030-01-01T00:00:00Z"], (201, key(access="readWrite", secretAccessKey=secret)))
    assert out["secretAccessKey"] == secret
    assert calls == [("POST", f"{SPACE}/keys", {}, dict(name="backup", access="readWrite", bucketIds=[BUCKET],
                                                         expiresAt="2030-01-01T00:00:00Z"))]
    assert run(["bucket", "key", "create", "backup", *AT_SITE], fails="--bucket")[1] == []
    assert run(["bucket", "key", "create", "b", *AT_SITE, "--bucket", BUCKET, "--expires-at", "soon"], fails="")[1] == []
    out, calls = run(["bucket", "key", "rotate", KEY, *AT_SITE, "--overlap-hours", "0"],
                     (201, key(secretAccessKey=secret)))
    assert out["secretAccessKey"] == secret
    assert calls == [("POST", f"{SPACE}/keys/{KEY}/rotate", {}, dict(overlapHours=0))]
    for answer, status in [((202, key(status="deleting")), "deleting"), ((204, None), "completed")]:
        out, calls = run(["bucket", "key", "revoke", KEY, *AT_SITE], answer)
        assert out["status"] == status and calls[0][:2] == ("DELETE", f"{SPACE}/keys/{KEY}")
    table, _ = run(["bucket", "key", "list", *AT_SITE], (200, [key()]), table=True)
    assert "STKEY" in table and "backup" in table, table
    print("PASS: access keys, whose secret is printed once")

    vm = str(uuid.UUID(int=5))
    access = dict(vmId=vm, buckets=[dict(id=BUCKET, name="assets", access="read")], status="pending")
    path = f"/api/vms/{vm}/buckets"
    for args, call in [
            ([vm], ("GET", path, {}, None)),
            (["grant", vm, BUCKET], ("PUT", f"{path}/{BUCKET}", {}, dict(access="read"))),
            (["grant", vm, BUCKET, "--write"], ("PUT", f"{path}/{BUCKET}", {}, dict(access="readWrite"))),
            (["revoke", vm, BUCKET], ("DELETE", f"{path}/{BUCKET}", {}, None))]:
        out, calls = run(["vm", "buckets", *args], (200, access))
        assert calls == [call] and out["buckets"][0]["name"] == "assets"
    print("PASS: buckets for VMs")

    space = dict(projectId=PROJECT, siteId=SITE, endpoint=ENDPOINT, reservedGB=5, status="pending", accountId="RGW1",
                 tenant="t")
    _, calls = run(["object-storage", "reserve", *AT_SITE, "--size", "5"], (200, space))
    assert calls == [("PUT", SPACE, {}, dict(reservedGB=5))]
    _, calls = run(["object-storage", "release", *AT_SITE], (202, space))
    assert calls[0][:2] == ("DELETE", SPACE)
    gateway = dict(endpoint=ENDPOINT, accessKey="AK", secretKey=secret)
    file = directory / "gateway.json"
    file.write_text(json.dumps(gateway))
    path = f"/api/sites/{SITE}/object-storage"
    out, calls = run(["object-storage", "gateway", "set", SITE, "--file", str(file)],
                     (200, dict(siteId=SITE, endpoint=ENDPOINT, adminEndpoint=ENDPOINT, accessKey="AK",
                                health="unknown")))
    assert calls == [("PUT", path, {}, gateway)] and secret not in json.dumps(out)
    certificate, private_key = directory / "cert.pem", directory / "key.pem"
    certificate.write_text("CERTIFICATE\n")
    private_key.write_text(secret)
    managed = dict(hostname="s3.example.com", port=8443, virtualAddress="10.0.0.50", dataLayout="erasure-2-2",
                   hostnames=[], isRunning=False)
    answer = dict(siteId=SITE, endpoint=ENDPOINT, adminEndpoint=ENDPOINT, accessKey="AK", health="unknown",
                  caCertificates="CA", managed=managed)
    files = ["--certificate-file", str(certificate), "--key-file", str(private_key)]
    renewal = dict(certificate="CERTIFICATE\n", privateKey=secret)
    run_gateway = ["object-storage", "gateway", "run", SITE]
    out, calls = run([*run_gateway, "--hostname", "s3.example.com", "--address", "10.0.0.50", "--data-layout",
                      "erasure-2-2", *files], (404, dict(error=True, reason="none")), (202, answer))
    assert calls == [("GET", path, {}, None),
                     ("PUT", f"{path}/managed", {}, dict(hostname="s3.example.com", virtualAddress="10.0.0.50",
                                                         dataLayout="erasure-2-2", **renewal))]
    assert secret not in json.dumps(out)
    # What isn't given stays.
    _, calls = run([*run_gateway, *files], (200, answer), (202, answer))
    assert calls[1][3] == dict(hostname="s3.example.com", port=8443, virtualAddress="10.0.0.50", caCertificates="CA",
                               **renewal)
    for more, query in [([], {}), (["--abandon-accounts"], dict(abandonAccounts="true"))]:
        _, calls = run(["object-storage", "gateway", "remove", SITE, *more], (204, None))
        assert calls == [("DELETE", path, query, None)]
    print("PASS: space for projects and gateways of sites")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory, \
         http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as fixture:
        threading.Thread(target=fixture.serve_forever, daemon=True).start()
        try:
            check(sys.argv[1], fixture, pathlib.Path(directory))
        finally:
            fixture.shutdown()
