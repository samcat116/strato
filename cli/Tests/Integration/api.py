"""Run python3 cli/Tests/Integration/api.py cli/.build/debug/strato after building.

Exercise `strato api` against a server on loopback: what reaches the wire, what
comes back, and what happens to the login.
"""
import base64
import email.parser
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

BLOB = bytes(range(256)) * 65536 * 3


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def body(self):
        if self.headers.get("Transfer-Encoding") != "chunked":
            return self.rfile.read(int(self.headers.get("Content-Length") or 0))
        chunks = []
        while size := int(self.rfile.readline(), 16):
            chunks.append(self.rfile.read(size))
            self.rfile.readline()
        self.rfile.readline()
        return b"".join(chunks)

    def reply(self, status, body=b"", *headers):
        self.send_response(status)
        for name, value in headers:
            self.send_header(name, value)
        if status != 204:
            self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def refresh(self, token):
        time.sleep(0.2)  # Long enough for the other processes to pile up.
        with self.server.lock:
            if token != self.server.refresh_token:
                self.server.replays += 1
                return self.reply(400, b'{"error":"invalid_grant"}', ("Content-Type", "application/json"))
            self.server.refreshes += 1
            self.server.access_token = f"st_{self.server.refreshes}"
            self.server.refresh_token = f"rt_{self.server.refreshes}"
            answer = dict(access_token=self.server.access_token, refresh_token=self.server.refresh_token,
                          token_type="Bearer", expires_in=3600)
        self.reply(200, json.dumps(answer).encode(), ("Content-Type", "application/json"))

    def handle_any(self):
        body = self.body()
        path = self.path.partition("?")[0]
        if path == "/oauth/token":
            return self.refresh(urllib.parse.parse_qs(body.decode())["refresh_token"][0])
        self.server.seen = (self.command, self.path, self.headers, body)
        if self.headers["Authorization"] == f"DPoP {self.server.access_token}":
            proof = self.headers["DPoP"]
            self.server.proofs.append(proof)
            if len(self.server.proofs) == 1:
                return self.reply(401, b'{"error":true,"reason":"too old"}',
                                  ("WWW-Authenticate", 'DPoP algs="ES256", error="invalid_dpop_proof"'))
        elif self.headers["Authorization"] != f"Bearer {self.server.access_token}":
            return self.reply(401, b'{"error":true,"reason":"expired"}')
        if path == "/redirect":
            return self.reply(302, b"moved", ("Location", "/elsewhere"))
        if path == "/refused":
            return self.reply(422, b'{"error":true,"reason":"too small"}', ("Retry-After", "3"))
        if path == "/empty":
            return self.reply(204)
        if path == "/twice":
            return self.reply(200, b"hello", ("Content-Length", "5"))
        if path == "/blob":
            return self.reply(206, BLOB[:1024]) if self.headers["Range"] else self.reply(200, BLOB)
        self.reply(200, b'{"ok":true}')

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = handle_any


def exercise(binary, server, root):
    env = dict(os.environ, XDG_CONFIG_HOME=str(root))
    (root / "strato").mkdir()
    login = root / "strato" / "credentials.json"
    origin = f"http://127.0.0.1:{server.server_port}"

    def run(*args, status=0, stdin=None):
        result = subprocess.run([binary, *args], env=env, capture_output=True, input=stdin, timeout=60)
        assert result.returncode == status, (args, result)
        return result

    def api(*args, **options):
        return run("api", *args, **options)

    run("context", "set", "fixture", "--server", origin)
    assert f"server:       {origin}" in run("context", "show", "fixture").stdout.decode()
    run("context", "show", "missing", status=1)

    login.write_text(json.dumps({"fixture": {
        "accessToken": "st_expired", "refreshToken": "rt_0", "expiresAt": "2020-01-01T00:00:00Z"}}))
    out = root / "out"
    processes = [subprocess.Popen([binary, "api", "/x", "--file", f"{out}{i}"], env=env) for i in range(8)]
    assert [process.wait(60) for process in processes] == [0] * 8
    assert (server.refreshes, server.replays) == (1, 0), "every process must share one refresh"
    print("PASS: processes started together refresh the login once")

    server.access_token = "st_revoked_early"
    server.refresh_token = json.loads(login.read_text())["fixture"]["refreshToken"]
    result = api("/x?a=b%20c&d=e", "-H", "X-Test: 1")
    assert result.stdout == b'{"ok":true}', "only the final answer is printed"
    assert server.seen[:2] == ("GET", "/x?a=b%20c&d=e") and server.seen[2]["X-Test"] == "1"
    print("PASS: a refused token is refreshed and the request repeated")

    api("/x", "-d", '{"a":1}')
    assert server.seen[0] == "POST" and server.seen[3] == b'{"a":1}'
    assert server.seen[2]["Content-Type"] == "application/json"
    body = root / "body.json"
    body.write_text('{"b":2}')
    api("/x", "-X", "put", "-d", f"@{body}")
    assert server.seen[0] == "PUT" and server.seen[3] == b'{"b":2}'
    api("/x", "-d", "@-", "-H", "Content-Type: text/plain", stdin=b"from stdin")
    assert server.seen[3] == b"from stdin" and server.seen[2]["Content-Type"] == "text/plain"
    api("/x", "-d", f"@{root}/missing", status=1)
    print("PASS: bodies from an argument, a file and standard input")

    disk = root / "disk.raw"
    disk.write_bytes(BLOB)
    api("/x", "-F", "kind=disk-image", "-F", f"file=@{disk}")
    _, _, headers, body = server.seen
    message = email.parser.BytesParser().parsebytes(
        b"Content-Type: " + headers["Content-Type"].encode() + b"\r\n\r\n" + body)
    kind, file = message.get_payload()
    assert kind.get_param("name", header="content-disposition") == "kind" and kind.get_payload() == "disk-image"
    assert file.get_param("name", header="content-disposition") == "file" and file.get_filename() == "disk.raw"
    assert body.count(BLOB) == 1
    print("PASS: multipart upload")

    api("/blob", "--file", str(out))
    assert out.read_bytes() == BLOB
    assert api("/blob", "-H", "Range: bytes=0-1023", "--file", str(out), "--status").stdout == b"206\n"
    assert out.read_bytes() == BLOB[:1024], "a shorter answer must replace the whole file"
    api("/x", "--file", "/dev/null")
    assert pathlib.Path("/dev/null").is_char_device()
    print("PASS: downloads, ranges and device files")

    result = api("/refused", status=1)
    assert result.stdout == b'{"error":true,"reason":"too small"}' and result.stderr == b"Error: too small (HTTP 422)\n"
    assert api("/refused", "--file", str(out), "--status").stdout == b"422\n"
    assert b"too small" in out.read_bytes()
    head, _, body = api("/refused", "--include", status=1).stdout.partition(b"\n\n")
    assert head.startswith(b"HTTP 422\n") and b"Retry-After: 3" in head and b"too small" in body
    assert api("/empty", "--include").stdout.startswith(b"HTTP 204\n")
    api("/redirect", status=1)
    assert server.seen[1] == "/redirect", "a redirect must not be followed"
    print("PASS: refusals, headers and redirects")

    if sys.platform == "linux":
        # The smoke test relies on this to catch a duplicate header (#517).
        assert b"Content-Length: 5, 5\n" in api("/twice", "--include").stdout
        print("PASS: a header sent twice shows twice")

    server.seen = None
    for args in (["http://example.com/x"], ["//example.com/x"], ["/x", "-H", "Authorization: Bearer x"], ["/x", "-H", "DPoP: x"],
                 ["/x", "-F", "a"]):
        api(*args, status=1)
    for args in (["/x", "--status"], ["/x", "--server", origin], ["/x", "-d", "1", "-F", "a=b"]):
        api(*args, status=64)
    assert server.seen is None
    print("PASS: refused before sending")

    server.access_token = "st_bound"
    login.write_text(json.dumps({"fixture": {
        "accessToken": "st_bound", "refreshToken": "rt_bound",
        "deviceKey": {"storage": "file", "data": base64.b64encode(b"\1" * 32).decode()}}}))
    refreshes = server.refreshes
    result = api("/x?a=b", "-F", f"file=@{disk}")
    assert result.stdout == b'{"ok":true}' and server.seen[3].count(BLOB) == 1
    assert len(set(server.proofs)) == 2 and server.refreshes == refreshes
    claims = server.proofs[1].split(".")[1]
    claims = json.loads(base64.urlsafe_b64decode(claims + "=" * (-len(claims) % 4)))
    assert (claims["htm"], claims["htu"]) == ("POST", f"{origin}/x"), claims
    print("PASS: a login with a key signs each request, and again after a refused signature")

    revoked = json.dumps({"fixture": {"accessToken": "st_revoked", "refreshToken": "rt_revoked"}})
    login.write_text(revoked)
    assert api("/x", "--file", str(out), "--status").stdout == b"401\n"
    assert out.read_bytes() == b'{"error":true,"reason":"expired"}'
    login.write_text(revoked)
    result = api("/x", status=1)
    assert result.stdout == b'{"error":true,"reason":"expired"}' and b"strato login" in result.stderr, result
    print("PASS: a login that can't be renewed shows the server's 401")

    out.write_text("kept")
    run("context", "set", "gone", "--server", "http://127.0.0.1:9")
    login.write_text(json.dumps({"gone": {"accessToken": "a", "refreshToken": "b"}}))
    result = api("/x", "--context", "gone", "--file", str(out), "--status", status=1)
    assert result.stdout == b"" and b"Network error" in result.stderr and out.read_text() == "kept"
    print("PASS: an unreachable server leaves the file alone")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as home, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as fixture:
        fixture.lock = threading.Lock()
        fixture.access_token, fixture.refresh_token = "st_0", "rt_0"
        fixture.refreshes = fixture.replays = 0
        fixture.seen = None
        fixture.proofs = []
        threading.Thread(target=fixture.serve_forever, daemon=True).start()
        try:
            exercise(sys.argv[1], fixture, pathlib.Path(home))
        finally:
            fixture.shutdown()
