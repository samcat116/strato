"""Run python3 cli/Tests/Integration/storage.py cli/.build/debug/strato after building.

Exercise storage command arguments, generated requests and byte transfers on loopback.
"""
import http.server
import json
import os
import pathlib
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import uuid


PROJECT, POOL, VOLUME, IMAGE, SNAPSHOT, VM, OPERATION = [str(uuid.UUID(int=i)) for i in range(1, 8)]
IMAGE_ROOT = f"/api/projects/{PROJECT}/images"
IMAGE_RESPONSE = dict(id=IMAGE, name="demo", description="", status="ready", architecture="x86_64",
                      artifacts=[], compatibleHypervisors=[])
VOLUME_RESPONSE = dict(id=VOLUME, name="disk", description="", environment="prod", size=1024,
                       sizeFormatted="1 KiB", volumeType="data", format="raw", status="available",
                       replicas=[], readonly=False, blockMode="conservative",
                       conditions=dict(converged=True, targetGeneration=1, observedGeneration=1))
# Exceeds the normal JSON request limit, and includes non-text bytes.
ARTIFACT = bytes(range(256)) * 131073


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def reply(self, value, status=200):
        raw = isinstance(value, bytes)
        body = value if raw else json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/octet-stream" if raw else "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def receive(self):
        assert self.headers["Authorization"] == "Bearer fixture"
        path, _, query = self.path.partition("?")
        if self.server.pause:
            started, release = self.server.pause
            if self.command == "GET":
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(ARTIFACT)))
                self.end_headers()
                self.wfile.write(ARTIFACT[:32768])
            else:
                assert self.command == "POST"
                assert self.rfile.read(1024)
            started.set()
            release.wait(20)
            self.close_connection = True
            return
        if self.headers.get("Transfer-Encoding") == "chunked":
            assert "Content-Length" not in self.headers
            body = bytearray()
            while size := int(self.rfile.readline(), 16):
                body.extend(self.rfile.read(size))
                assert self.rfile.read(2) == b"\r\n"
            assert self.rfile.readline() == b"\r\n"
        else:
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if "application/json" in self.headers.get("Content-Type", ""):
            body = json.loads(body)
        self.server.last = (self.command, path, dict(urllib.parse.parse_qsl(query)), body)
        if path.endswith("/download") or path.endswith("/artifacts/memory"):
            if self.server.fail:
                return self.reply({"reason": "artifact unavailable"}, 409)
            return self.reply(ARTIFACT)
        if path.endswith("/storage-pools"):
            return self.reply([dict(id=POOL, name="shared", mode="ceph")])
        if path.endswith("/status"):
            return self.reply(dict(id=IMAGE, status="ready"))
        if path.startswith(IMAGE_ROOT):
            return self.reply(IMAGE_RESPONSE)
        if path.startswith("/api/operations/"):
            return self.reply(dict(resourceKind="volume", resourceId=VOLUME, kind="resize", status="succeeded"))
        if self.command == "GET" and path in ["/api/volumes", f"/api/volumes/{VOLUME}"]:
            volume = dict(VOLUME_RESPONSE, size=64 << 30, sizeFormatted="64 GiB",
                          observedSize=40 << 30, observedSizeFormatted="40 GiB",
                          ioLimits=dict(iopsTotal=500), conditions=dict(
                              converged=False, targetGeneration=2, observedGeneration=1,
                              degraded=dict(sinceGeneration=2, reason="grow refused")))
            if path == "/api/volumes":
                return self.reply(dict(items=[volume], total=1, limit=500, offset=0))
            return self.reply(volume)
        if self.command == "GET" and path == f"/api/sandboxes/{VM}/snapshots":
            items = [dict(name="local", status="ready", exportDesired=False),
                     dict(name="remote", status="ready", exportDesired=True, exportedAt="2025-04-01T12:00:00Z"),
                     dict(name="failed", status="error", exportDesired=True, errorMessage="upload failed")]
            return self.reply(dict(items=items, total=len(items), limit=500, offset=0))
        if self.command == "GET":
            return self.reply(dict(items=[], total=0, limit=500, offset=0))
        if self.command == "PUT":
            return self.reply(VOLUME_RESPONSE)
        result = VOLUME_RESPONSE
        if path.endswith("/snapshot") or path.endswith("/export") or (self.command == "DELETE" and "/snapshots/" in path):
            result = dict(id=SNAPSHOT, name="snap", description="", environment="prod", size=1024,
                          sizeFormatted="1 KiB", status="available", exportDesired=True)
        if path.startswith("/api/vms/"):
            if path.endswith("/restore"):
                result = dict(id=VM, name="web", description="", image="linux", status="Running", cpu=1,
                              maxCpu=2, memory=1024, maxMemory=2048, memoryFormatted="1 KiB", disk=4096,
                              diskFormatted="4 KiB", networkInterfaces=[], conditions=VOLUME_RESPONSE["conditions"])
            else:
                result = dict(id=SNAPSHOT, name="snap", description="", status="ready")
        return self.reply(dict(resource=result, mutationId=OPERATION, targetGeneration=2), 202)

    do_GET = do_POST = do_PUT = do_DELETE = receive


def exercise(binary, server, directory):
    config = directory / "strato"
    config.mkdir()
    (config / "config.toml").write_text(
        f'current-context = "test"\n[contexts.test]\nserver = "http://127.0.0.1:{server.server_port}"\n'
        f'project = "{PROJECT}"\n')
    (config / "credentials.json").write_text(json.dumps({"test": dict(accessToken="fixture", refreshToken="test")}))

    env = dict(os.environ, XDG_CONFIG_HOME=str(directory), TMPDIR=str(directory))

    def cli(*args, reject=False, table=False):
        server.last = None
        p = subprocess.run([binary, *args, "-o", "table" if table else "json"], env=env,
                           capture_output=True, text=True, timeout=30)
        if reject:
            assert p.returncode > 0 and not p.stdout, (args, p.stderr)
            return p.stderr
        assert p.returncode == 0, (args, p.stderr)
        return p.stdout if table else json.loads(p.stdout)

    details = " ".join(cli("volume", "get", VOLUME, table=True).split())
    for field in ("requested size 64 GiB", "observed size 40 GiB", "requested IOPS limit 500",
                  "applied IOPS limit none reported", "converged no", "last error grow refused"):
        assert field in details, details
    volumes = cli("volume", "list", table=True)
    assert all(text in volumes for text in ("REQUESTED SIZE", "64 GiB", "OBSERVED SIZE", "40 GiB", "grow refused"))
    snapshots = cli("sandbox", "snapshot", "list", VM, table=True)
    assert "EXPORT REQUESTED" in snapshots and "EXPORTED" in snapshots and "upload failed" in snapshots
    assert "no" in snapshots.splitlines()[1] and "2025-" in snapshots.splitlines()[2], snapshots
    print("PASS: requested and applied volume state, sandbox export progress")

    cli("volume", "delete", VOLUME, "--lost-agent-id", VM, "--no-wait")
    assert server.last[:3] == ("DELETE", f"/api/volumes/{VOLUME}", {"lostAgentId": VM})
    assert cli("volume", "pools")[0]["id"] == POOL
    receipt = cli("volume", "create", "disk", "--size", "5", "--format", "raw", "--pool", POOL,
                  "--environment", "prod", "--source-snapshot", SNAPSHOT, "--no-wait")
    assert receipt == {"operationId": OPERATION, "resourceId": VOLUME}
    assert server.last[3] == dict(name="disk", projectId=PROJECT, sizeGB=5, format="raw", poolId=POOL,
                                  environment="prod", sourceSnapshotId=SNAPSHOT)
    cli("volume", "create", "disk", "--size", "1", "--source-snapshot", SNAPSHOT, "--source-image", IMAGE, reject=True)
    assert server.last is None
    cli("volume", "attach", VOLUME, "--vm", VM, "--read-only", "--block-mode", "cached-shared", "--no-wait")
    assert server.last[3] == dict(vmId=VM, readonly=True, blockMode="cachedShared")
    cli("volume", "detach", VOLUME, "--no-wait")
    assert server.last[1].endswith("/detach")
    assert cli("volume", "resize", VOLUME, "--size", "10")["status"] == "succeeded"
    assert server.last[1] == f"/api/operations/{OPERATION}"
    cli("volume", "update", VOLUME, "--name", "changed")
    assert server.last[3] == {"name": "changed"}
    cli("volume", "set-io-limits", VOLUME, reject=True)
    assert server.last is None
    cli("volume", "set-io-limits", VOLUME, "--clear", "--no-wait")
    assert server.last[3] == {}
    cli("volume", "set-io-limits", VOLUME, "--iops", "100", "--bps", "2048", "--no-wait")
    assert server.last[3] == dict(iopsTotal=100, bpsTotal=2048)
    cli("volume", "clone", VOLUME, "--name", "copy", "--no-wait")
    assert server.last[3] == {"name": "copy"}
    cli("volume", "snapshot", "list")
    assert server.last[2]["project_id"] == PROJECT
    for resource, owner in [("volume", VOLUME), ("vm", VM)]:
        cli(resource, "snapshot", "list", owner)
        assert server.last[1].endswith(f"/{owner}/snapshots")
        cli(resource, "snapshot", "create", owner, "--name", "snap", "--ttl", "300", "--no-wait")
        assert server.last[3] == dict(name="snap", ttlSeconds=300)
        cli(resource, "snapshot", "delete", owner, SNAPSHOT, "--no-wait")
        assert server.last[:2] == ("DELETE", f"/api/{resource}s/{owner}/snapshots/{SNAPSHOT}")
        restored = cli(resource, "snapshot", "restore", owner, SNAPSHOT, "--no-wait")
        assert server.last[1].endswith(f"/snapshots/{SNAPSHOT}/restore")
        assert restored["resourceId"] == owner
    cli("volume", "snapshot", "export", VOLUME, SNAPSHOT, "--no-wait")
    assert server.last[1].endswith(f"/snapshots/{SNAPSHOT}/export")
    print("PASS: volumes, pools, mutations and snapshots")

    cli("image", "create", "demo", "--url", "https://example.test/disk.raw")
    assert server.last[3] == dict(name="demo", sourceURL="https://example.test/disk.raw")
    cli("image", "update", IMAGE, "--default-cpu", "4")
    assert server.last[3] == dict(defaultCpu=4)
    assert cli("image", "status", IMAGE)["status"] == "ready"
    cli("image", "artifact", "fetch", IMAGE, "kernel", "--url", "https://example.test/vmlinuz")
    assert server.last[3] == dict(kind="kernel", sourceURL="https://example.test/vmlinuz")
    cli("image", "artifact", "delete", IMAGE, "kernel")
    assert server.last[:2] == ("DELETE", f"{IMAGE_ROOT}/{IMAGE}/artifacts/kernel")
    source = directory / "disk.raw"
    source.write_bytes(ARTIFACT)
    cli("image", "create", "demo", "--file", source, "--format", "raw")
    assert b'filename="disk.raw"' in server.last[3] and ARTIFACT in server.last[3]
    cli("image", "artifact", "upload", IMAGE, "rootfs", "--file", source)
    assert server.last[2] == dict(kind="rootfs") and ARTIFACT in server.last[3]
    target = directory / "download.raw"
    cli("image", "download", IMAGE, "--file", target)
    assert target.read_bytes() == ARTIFACT and server.last[2] == dict(artifact="disk-image")
    cli("image", "download", IMAGE, "--file", target, reject=True)
    assert server.last is None and target.read_bytes() == ARTIFACT
    target.unlink()
    server.fail = True
    assert "artifact unavailable" in cli("image", "download", IMAGE, "--file", target, reject=True)
    assert not target.exists()
    server.fail = False
    cli("sandbox", "snapshot", "download", VM, SNAPSHOT, "memory", "--file", target)
    assert target.read_bytes() == ARTIFACT and target.stat().st_mode & 0o077 == 0
    assert not list(directory.glob(".strato-*"))
    print("PASS: images, artifact uploads and downloads, download failure cleanup")

    for sig in (signal.SIGINT, signal.SIGTERM):
        for args in (["image", "artifact", "upload", IMAGE, "kernel", "--file", source],
                     ["sandbox", "snapshot", "download", VM, SNAPSHOT, "memory", "--file", directory / "partial"]):
            started, release = server.pause = (threading.Event(), threading.Event())
            proc = subprocess.Popen([binary, *args], env=env, stderr=subprocess.PIPE, stdout=subprocess.PIPE)
            try:
                assert started.wait(10), (args, proc.poll())
                deadline = time.monotonic() + 5
                while not any(f.stat().st_size for f in directory.glob(".strato-*/artifact")):
                    assert time.monotonic() < deadline, args
                    time.sleep(0.01)
                proc.send_signal(sig)
                stdout, stderr = proc.communicate(timeout=5)
                assert proc.returncode in (-sig, 128 + sig) and not stdout, (args, proc.returncode, stderr)
                assert not (directory / "partial").exists() and not list(directory.glob(".strato-*"))
            finally:
                release.set()
                server.pause = None
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
    print("PASS: upload and download cleanup after SIGINT and SIGTERM")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as home, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as fixture:
        fixture.fail = False
        fixture.pause = None
        threading.Thread(target=fixture.serve_forever, daemon=True).start()
        try:
            exercise(sys.argv[1], fixture, pathlib.Path(home))
        finally:
            fixture.shutdown()
