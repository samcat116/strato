#!/usr/bin/env python3
"""Live acceptance test for STR-312 (suspended sandboxes) on a Firecracker agent host.

Proves on real KVM what the fixture suites cannot:

1. A running sandbox holds a live Firecracker VMM with resident guest memory.
2. `POST stop {"suspend": true}` converges to Suspended with verified,
   VMM-destroyed evidence, and the host really has no VMM process or cgroup
   memory left for it. With --quota, the reserved memory drops by the
   sandbox's grant while the sandbox count stays.
3. Optionally (--restart-agent-command), the agent restarts while the sandbox
   is suspended and does not recreate it.
4. `POST start` restores it in place: same kernel boot, same workload PID, a
   counter that continued from where it stopped, and an unchanged in-memory
   ballast. With --quota, the reservation returns.
5. Optionally (--burst N), N more sandboxes are suspended and then started at
   once. The script reports p50/p95/p99 restore latency (client-observed and
   agent-reported) and the most restores it saw in flight on the host, which
   must not exceed --restore-cap.

Run it as root on the agent host (it reads /proc and the cgroup tree), with
the strato CLI on PATH or passed by --strato. The CLI is used only for guest
exec. Every sandbox it creates is deleted on exit unless --keep is given.
Only the Python standard library is required.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import pathlib
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

GIB = 1024**3
MIB = 1024**2

# The workload runs as the sandbox's main process. It fills an in-memory
# ballast so the VMM has real resident pages, records its hash and its own
# PID, then ticks a counter once a second for as long as it lives.
WORKLOAD = r"""
d=/dev/shm; [ -d "$d" ] && [ -w "$d" ] || d=/tmp
dd if=/dev/urandom of="$d/str312-ballast" bs=1048576 count={ballast_mib} 2>/dev/null
echo "$d/str312-ballast" > /tmp/str312-ballast.path
sha256sum "$d/str312-ballast" | cut -d' ' -f1 > /tmp/str312-ballast.sha
echo $$ > /tmp/str312-pid
i=0
while :; do i=$((i+1)); echo "$i" > /tmp/str312-counter; sleep 1; done
"""

# Prints key=value lines the script compares across a suspend/resume cycle.
PROBE = r"""
echo "boot=$(cat /proc/sys/kernel/random/boot_id)"
pid=$(cat /tmp/str312-pid 2>/dev/null); echo "pid=$pid"
if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then echo alive=yes; else echo alive=no; fi
echo "counter=$(cat /tmp/str312-counter 2>/dev/null)"
echo "expected=$(cat /tmp/str312-ballast.sha 2>/dev/null)"
p=$(cat /tmp/str312-ballast.path 2>/dev/null)
if [ -n "$p" ] && [ -f "$p" ]; then echo "actual=$(sha256sum "$p" | cut -d' ' -f1)"; else echo actual=; fi
"""


class Failure(Exception):
    pass


def ok(message: str) -> None:
    print(f"  ok: {message}", flush=True)


def note(message: str) -> None:
    print(f"  .. {message}", flush=True)


def percentile(values: list[float], p: float) -> float:
    """Nearest-rank percentile; values need not be sorted."""
    ordered = sorted(values)
    rank = max(1, math.ceil(p / 100 * len(ordered)))
    return ordered[rank - 1]


class API:
    def __init__(self, origin: str, key: str, ca_file: str | None, rate: float):
        self.origin = origin.rstrip("/")
        self.key = key
        self.context = ssl.create_default_context(cafile=ca_file) if ca_file else None
        # The control plane rate-limits each caller (RATE_LIMIT_API_MAX per
        # window, 300/min by default). Pace every request this run makes, so a
        # burst's parallel waiters share the budget instead of tripping it.
        self.interval = 1 / rate if rate > 0 else 0
        self.pace_lock = threading.Lock()
        self.next_slot = 0.0

    def pace(self) -> None:
        with self.pace_lock:
            now = time.monotonic()
            slot = max(now, self.next_slot)
            self.next_slot = slot + self.interval
        if slot > now:
            time.sleep(slot - now)

    def call(self, method: str, path: str, body: dict | None = None) -> tuple[int, dict]:
        for _ in range(5):
            code, payload, retry_after = self.call_once(method, path, body)
            if code != 429:
                return code, payload
            time.sleep(min(max(retry_after, 1.0), 15.0))
        return code, payload

    def call_once(self, method: str, path: str, body: dict | None) -> tuple[int, dict, float]:
        self.pace()
        data = None if body is None else json.dumps(body).encode()
        request = urllib.request.Request(self.origin + path, data=data, method=method)
        request.add_header("Authorization", f"Bearer {self.key}")
        if data is not None:
            request.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(request, context=self.context, timeout=60) as response:
                raw = response.read()
                return response.status, json.loads(raw) if raw else {}, 0.0
        except urllib.error.HTTPError as error:
            raw = error.read()
            try:
                retry_after = float(error.headers.get("Retry-After") or 0)
            except ValueError:
                retry_after = 0.0
            try:
                return error.code, json.loads(raw) if raw else {}, retry_after
            except json.JSONDecodeError:
                return error.code, {"raw": raw.decode(errors="replace")}, retry_after

    def expect(self, label: str, method: str, path: str, status: int, body: dict | None = None) -> dict:
        code, payload = self.call(method, path, body)
        if code != status:
            raise Failure(f"{label} returned {code}, expected {status}: {json.dumps(payload)}")
        return payload


class Host:
    """What the agent host's kernel says about a sandbox's VMM."""

    @staticmethod
    def vmm_pids(sandbox_id: str) -> list[int]:
        pids = []
        for entry in pathlib.Path("/proc").iterdir():
            if not entry.name.isdigit():
                continue
            try:
                argv = (entry / "cmdline").read_bytes().split(b"\0")
            except OSError:
                continue
            if not argv or not argv[0]:
                continue
            # Same match as SwiftFirecracker's process discovery: the agent may
            # point firecracker_binary_path at a version-named executable.
            name = os.path.basename(argv[0].decode(errors="replace"))
            if name != "firecracker" and not name.startswith("firecracker-"):
                continue
            if any(sandbox_id.encode() in arg for arg in argv[1:]):
                pids.append(int(entry.name))
        return pids

    @staticmethod
    def suspension_phase(records: pathlib.Path, sandbox_id: str) -> str | None:
        """The agent's durable suspension journal phase (records are named by upper-case UUID)."""
        try:
            return json.loads((records / f"{sandbox_id.upper()}.json").read_text()).get("phase")
        except (OSError, ValueError):
            return None

    @staticmethod
    def rss_bytes(pid: int) -> int:
        for line in pathlib.Path(f"/proc/{pid}/status").read_text().splitlines():
            if line.startswith("VmRSS:"):
                return int(line.split()[1]) * 1024
        return 0

    @staticmethod
    def cgroup_dir(pid: int) -> pathlib.Path | None:
        for line in pathlib.Path(f"/proc/{pid}/cgroup").read_text().splitlines():
            if line.startswith("0::"):
                return pathlib.Path("/sys/fs/cgroup") / line[3:].lstrip("/")
        return None

    @staticmethod
    def cgroup_memory(path: pathlib.Path | None) -> int | None:
        if path is None:
            return None
        try:
            return int((path / "memory.current").read_text())
        except (OSError, ValueError):
            return None


class Run:
    def __init__(self, args: argparse.Namespace):
        self.args = args
        self.api = API(args.origin, args.api_key, args.ca_file, args.api_rate)
        self.created: list[str] = []
        self.lock = threading.Lock()
        self.config_dir = tempfile.mkdtemp(prefix="str312-cli-")
        credentials = pathlib.Path(self.config_dir) / "strato"
        credentials.mkdir()
        (credentials / "credentials.json").write_text(
            json.dumps({"default": {"accessToken": args.api_key, "refreshToken": "unused"}}))
        os.chmod(credentials / "credentials.json", 0o600)
        self.report: dict = {}

    # MARK: API helpers

    def create(self, name: str, memory_mib: int, ballast_mib: int) -> str:
        body = {
            "name": name,
            "projectId": self.args.project,
            "image": self.args.image,
            "cpus": 1,
            "memory": memory_mib * MIB,
            "entrypoint": ["/bin/sh", "-c"],
            "cmd": [WORKLOAD.format(ballast_mib=ballast_mib)],
        }
        if self.args.network:
            body["networkId"] = self.args.network
        accepted = self.api.expect(f"create {name}", "POST", "/api/sandboxes", 202, body)
        sandbox_id = accepted["resource"]["id"]
        with self.lock:
            self.created.append(sandbox_id)
        # A sandbox created without restoreFrom converges to Stopped; the
        # workload runs only after an explicit start.
        self.wait(sandbox_id, accepted["targetGeneration"], f"create {name}", status="Stopped")
        self.start(sandbox_id)
        return sandbox_id

    def detail(self, sandbox_id: str) -> dict:
        return self.api.expect("get sandbox", "GET", f"/api/sandboxes/{sandbox_id}", 200)

    def wait(self, sandbox_id: str, generation: int, label: str, status: str | None = None) -> dict:
        deadline = time.monotonic() + self.args.timeout
        last: dict = {}
        while time.monotonic() < deadline:
            last = self.detail(sandbox_id)
            conditions = last.get("conditions", {})
            degraded = conditions.get("degraded")
            if degraded and degraded.get("sinceGeneration") == generation:
                raise Failure(f"{label} degraded at generation {generation}: {degraded.get('reason')}")
            if conditions.get("converged") and conditions.get("observedGeneration", -1) >= generation:
                if status is None or last.get("status") == status:
                    return last
            time.sleep(0.25)
        raise Failure(f"timed out waiting for {label} at generation {generation}: {json.dumps(last)}")

    def suspend(self, sandbox_id: str) -> dict:
        accepted = self.api.expect(
            "suspend", "POST", f"/api/sandboxes/{sandbox_id}/stop", 202, {"suspend": True})
        return self.wait(sandbox_id, accepted["targetGeneration"], "suspend", status="Suspended")

    def start(self, sandbox_id: str) -> tuple[dict, float]:
        began = time.monotonic()
        accepted = self.api.expect("start", "POST", f"/api/sandboxes/{sandbox_id}/start", 202)
        detail = self.wait(sandbox_id, accepted["targetGeneration"], "start", status="Running")
        return detail, time.monotonic() - began

    def quota_reserved(self) -> dict | None:
        if not self.args.quota:
            return None
        usage = self.api.expect("quota usage", "GET", f"/api/quotas/{self.args.quota}/usage", 200)
        return usage["reserved"]

    # MARK: Guest helpers

    def exec(self, sandbox_id: str, script: str) -> str:
        command = [self.args.strato, "sandbox", "exec", sandbox_id, "--server", self.args.origin,
                   "--", "/bin/sh", "-c", script]
        env = dict(os.environ, XDG_CONFIG_HOME=self.config_dir)
        result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=120,
                                stdin=subprocess.DEVNULL)
        if result.returncode != 0:
            raise Failure(f"exec in {sandbox_id} exited {result.returncode}: {result.stderr.strip()}")
        return result.stdout

    def preflight_cli(self) -> None:
        """Fail before creating anything if the CLI can't reach the control plane.

        The CLI (HTTP and the exec WebSocket) trusts only the system store, so
        a CA passed by --ca-file alone would otherwise surface as a failed
        workload probe after the sandbox already exists.
        """
        command = [self.args.strato, "sandbox", "list", "--server", self.args.origin, "-o", "json"]
        env = dict(os.environ, XDG_CONFIG_HOME=self.config_dir)
        try:
            result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=60,
                                    stdin=subprocess.DEVNULL)
        except FileNotFoundError:
            raise Failure(f"strato CLI not found at {self.args.strato!r}; pass --strato") from None
        if result.returncode != 0:
            hint = " Install the control plane's CA in the system trust store." if self.args.ca_file else ""
            raise Failure(f"the strato CLI cannot reach {self.args.origin}: {result.stderr.strip()}{hint}")
        ok("strato CLI reaches the control plane")

    def probe(self, sandbox_id: str) -> dict[str, str]:
        values = {}
        for line in self.exec(sandbox_id, PROBE).splitlines():
            key, _, value = line.partition("=")
            values[key.strip()] = value.strip()
        return values

    def wait_workload(self, sandbox_id: str) -> dict[str, str]:
        deadline = time.monotonic() + self.args.timeout
        last: dict[str, str] = {}
        while time.monotonic() < deadline:
            last = self.probe(sandbox_id)
            if last.get("expected") and last.get("alive") == "yes" and last.get("counter"):
                return last
            time.sleep(1)
        raise Failure(f"workload in {sandbox_id} never became ready: {last}")

    # MARK: Host assertions

    def assert_no_vmm(self, sandbox_id: str, cgroup: pathlib.Path | None, label: str) -> None:
        pids = Host.vmm_pids(sandbox_id)
        if pids:
            raise Failure(f"{label}: Firecracker still running for {sandbox_id}: pids {pids}")
        remaining = Host.cgroup_memory(cgroup)
        if remaining is not None and remaining > self.args.floor_mib * MIB:
            raise Failure(f"{label}: cgroup {cgroup} still holds {remaining} bytes")
        ok(f"{label}: no VMM process; cgroup memory "
           + ("gone" if remaining is None else f"{remaining} bytes"))

    # MARK: Scenarios

    def single(self) -> None:
        args = self.args
        print("STR-312 suspend/resume on real Firecracker")
        self.preflight_cli()
        quota_before = self.quota_reserved()
        sandbox_id = self.create(f"str312-{os.getpid()}", args.memory_mib, args.ballast_mib)
        ok(f"created and started {sandbox_id}")
        before = self.wait_workload(sandbox_id)
        ok(f"workload ready (pid {before['pid']}, counter {before['counter']})")

        pids = Host.vmm_pids(sandbox_id)
        if len(pids) != 1:
            raise Failure(f"expected one Firecracker for {sandbox_id}, found {pids}")
        rss_running = Host.rss_bytes(pids[0])
        cgroup = Host.cgroup_dir(pids[0])
        cgroup_running = Host.cgroup_memory(cgroup)
        if rss_running < args.ballast_mib * MIB:
            raise Failure(f"running VMM RSS {rss_running} is below the {args.ballast_mib} MiB ballast")
        ok(f"running VMM pid {pids[0]} RSS {rss_running // MIB} MiB, cgroup {cgroup}")
        quota_running = self.quota_reserved()

        suspended = self.suspend(sandbox_id)
        evidence = suspended.get("suspension") or {}
        if not (evidence.get("verified") and evidence.get("vmmDestroyed")):
            raise Failure(f"Suspended without verified, VMM-destroyed evidence: {evidence}")
        ok(f"Suspended with checkpoint {evidence['checkpointId']} "
           f"({evidence['storageBytes'] // MIB} MiB on disk)")
        self.assert_no_vmm(sandbox_id, cgroup, "after suspend")
        quota_suspended = self.quota_reserved()
        if quota_running is not None and quota_suspended is not None:
            released = quota_running["memoryGB"] - quota_suspended["memoryGB"]
            if released < args.memory_mib / 1024 - 0.001:
                raise Failure(f"quota released {released:.3f} GiB, expected at least {args.memory_mib / 1024}")
            if quota_suspended["sandboxes"] != quota_running["sandboxes"]:
                raise Failure("suspension changed the quota's sandbox count")
            ok(f"quota released {released:.3f} GiB of memory and kept the sandbox count")

        if args.restart_agent_command:
            note(f"restarting agent: {args.restart_agent_command}")
            subprocess.run(args.restart_agent_command, shell=True, check=True)
            time.sleep(args.agent_settle_seconds)
            self.assert_no_vmm(sandbox_id, cgroup, "after agent restart")
            if self.detail(sandbox_id).get("status") != "Suspended":
                raise Failure("agent restart moved the sandbox out of Suspended")
            ok("agent restart kept the sandbox suspended")

        restored, elapsed = self.start(sandbox_id)
        after = self.probe(sandbox_id)
        problems = []
        if after.get("boot") != before.get("boot"):
            problems.append(f"kernel rebooted ({before.get('boot')} -> {after.get('boot')})")
        if after.get("pid") != before.get("pid") or after.get("alive") != "yes":
            problems.append(f"workload process lost ({before.get('pid')} -> {after.get('pid')}, "
                            f"alive={after.get('alive')})")
        if not after.get("counter", "").isdigit() or int(after["counter"]) < int(before["counter"]):
            problems.append(f"counter went from {before['counter']} to {after.get('counter')}")
        if not after.get("actual") or after.get("actual") != before.get("expected"):
            problems.append("in-memory ballast changed or disappeared")
        if problems:
            raise Failure("restore did not preserve the workload: " + "; ".join(problems))
        agent_ms = (restored.get("suspension") or {}).get("restoreDurationMilliseconds")
        ok(f"restored in {elapsed:.2f}s (agent reported {agent_ms} ms); same boot, PID, "
           f"counter {before['counter']} -> {after['counter']}, ballast intact")
        new_pids = Host.vmm_pids(sandbox_id)
        rss_restored = Host.rss_bytes(new_pids[0]) if len(new_pids) == 1 else None
        quota_restored = self.quota_reserved()
        if quota_running is not None and quota_restored is not None:
            if abs(quota_restored["memoryGB"] - quota_running["memoryGB"]) > 0.001:
                raise Failure(f"quota memory after start {quota_restored['memoryGB']} "
                              f"!= {quota_running['memoryGB']} before suspend")
            ok("quota memory reservation returned on start")

        self.report["single"] = {
            "sandboxId": sandbox_id,
            "memoryMiB": args.memory_mib,
            "ballastMiB": args.ballast_mib,
            "runningVmmRssBytes": rss_running,
            "runningCgroupMemoryBytes": cgroup_running,
            "suspendedVmmRssBytes": 0,
            "restoredVmmRssBytes": rss_restored,
            "checkpointBytes": evidence.get("storageBytes"),
            "restoreSecondsClient": round(elapsed, 3),
            "restoreMillisecondsAgent": agent_ms,
            "agentRestarted": bool(args.restart_agent_command),
            "quotaBefore": quota_before,
            "quotaRunning": quota_running,
            "quotaSuspended": quota_suspended,
        }

    def burst(self) -> None:
        args = self.args
        count = args.burst
        print(f"STR-312 concurrent restore burst ({count} sandboxes, cap {args.restore_cap})")
        ids: list[str] = [""] * count
        errors: list[BaseException] = []

        def parallel(work) -> None:
            threads = [threading.Thread(target=self._guard, args=(work, i, errors)) for i in range(count)]
            for thread in threads:
                thread.start()
            for thread in threads:
                thread.join()
            if errors:
                raise Failure(f"{len(errors)} burst operations failed; first: {errors[0]}")

        def create(i: int) -> None:
            ids[i] = self.create(f"str312-burst-{os.getpid()}-{i}", args.burst_memory_mib,
                                 args.burst_ballast_mib)
            self.wait_workload(ids[i])

        parallel(create)
        ok(f"created {count} sandboxes with running workloads")
        boots = {sandbox_id: self.probe(sandbox_id)["boot"] for sandbox_id in ids}
        parallel(lambda i: self.suspend(ids[i]))
        for sandbox_id in ids:
            if Host.vmm_pids(sandbox_id):
                raise Failure(f"{sandbox_id} still has a VMM after suspension")
        ok(f"all {count} suspended with no VMM left")

        records = pathlib.Path(args.suspension_records)
        if not all(Host.suspension_phase(records, sandbox_id) == "suspended" for sandbox_id in ids):
            raise Failure(f"no 'suspended' journal for every burst sandbox under {records}; "
                          "pass --suspension-records <vm_storage_path>/suspension-records")
        in_flight_max = 0
        stop_sampling = threading.Event()
        client_seconds: dict[str, float] = {}

        # A restore holds the agent's permit from its durable `restoring`
        # commit through `resumed`, so the journal is the in-flight count.
        def sample() -> None:
            nonlocal in_flight_max
            while not stop_sampling.is_set():
                phases = [Host.suspension_phase(records, sandbox_id) for sandbox_id in ids]
                in_flight_max = max(in_flight_max, sum(phase in ("restoring", "resuming") for phase in phases))
                time.sleep(0.02)

        def start(i: int) -> None:
            _, elapsed = self.start(ids[i])
            with self.lock:
                client_seconds[ids[i]] = elapsed

        sampler = threading.Thread(target=sample, daemon=True)
        sampler.start()
        began = time.monotonic()
        try:
            parallel(start)
        finally:
            stop_sampling.set()
            sampler.join()
        wall = time.monotonic() - began

        agent_ms = []
        for sandbox_id in ids:
            value = (self.detail(sandbox_id).get("suspension") or {}).get("restoreDurationMilliseconds")
            if value is not None:
                agent_ms.append(float(value))
            if self.probe(sandbox_id)["boot"] != boots[sandbox_id]:
                raise Failure(f"{sandbox_id} rebooted instead of restoring")
        client_ms = [seconds * 1000 for seconds in client_seconds.values()]
        summary = {
            "count": count,
            "memoryMiB": args.burst_memory_mib,
            "wallSeconds": round(wall, 3),
            "maxRestoresInFlightObserved": in_flight_max,
            "restoreCap": args.restore_cap,
            "clientMilliseconds": {f"p{p}": round(percentile(client_ms, p)) for p in (50, 95, 99)},
        }
        if agent_ms:
            summary["agentMilliseconds"] = {f"p{p}": round(percentile(agent_ms, p)) for p in (50, 95, 99)}
        self.report["burst"] = summary
        ok(f"all {count} restored in {wall:.1f}s with the same boot IDs")
        ok(f"client p50/p95/p99 = {summary['clientMilliseconds']} ms")
        if agent_ms:
            ok(f"agent p50/p95/p99 = {summary['agentMilliseconds']} ms")
        if in_flight_max > args.restore_cap:
            raise Failure(f"saw {in_flight_max} restores in flight, above the cap of {args.restore_cap}")
        ok(f"at most {in_flight_max} restores in flight (cap {args.restore_cap}; journal sampled every 20 ms)")

    def _guard(self, work, index: int, errors: list[BaseException]) -> None:
        try:
            work(index)
        except BaseException as error:  # noqa: BLE001 - reported by the caller
            with self.lock:
                errors.append(error)

    def cleanup(self) -> None:
        if self.args.keep:
            if self.created:
                print(f"kept sandboxes: {' '.join(self.created)}")
            return
        for sandbox_id in self.created:
            self.api.call("DELETE", f"/api/sandboxes/{sandbox_id}")
        subprocess.run(["rm", "-rf", self.config_dir], check=False)


def parse(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=__doc__.split("\n\n")[0],
        epilog="Example: sudo deploy/compose/sandbox-suspend-test.py --origin \"$ORIGIN\" "
               "--api-key \"$(cat \"$KEY_FILE\")\" --project \"$PROJECT_ID\" --quota \"$QUOTA_ID\" --burst 10")
    parser.add_argument("--origin", default=os.environ.get("ORIGIN"))
    parser.add_argument("--api-key", default=os.environ.get("STRATO_API_KEY"))
    parser.add_argument("--project", required=True)
    parser.add_argument("--image", default="docker.io/library/busybox:latest",
                        help="OCI image with /bin/sh, dd, sha256sum and sleep (default: busybox).")
    parser.add_argument("--network", help="Logical network UUID; omit for a NIC-less sandbox.")
    parser.add_argument("--quota", help="Quota UUID whose reserved usage covers --project.")
    parser.add_argument("--strato", default="strato", help="Path to the strato CLI.")
    parser.add_argument("--api-rate", type=float, default=4.0,
                        help="Most API requests per second this run sends, below the control plane's "
                             "per-caller limit (default 4; 0 = unpaced). Agent restore times are unaffected; "
                             "client latencies are measured at this polling resolution.")
    parser.add_argument("--ca-file",
                        help="CA bundle for this script's own API calls. The strato CLI used for guest exec "
                             "reads only the system trust store, so a private CA must also be installed there.")
    parser.add_argument("--memory-mib", type=int, default=512)
    parser.add_argument("--ballast-mib", type=int, default=192)
    parser.add_argument("--floor-mib", type=int, default=0,
                        help="Largest cgroup memory a suspended sandbox may keep if its cgroup survives.")
    parser.add_argument("--restart-agent-command",
                        help="Shell command that restarts the agent while the sandbox is suspended.")
    parser.add_argument("--agent-settle-seconds", type=int, default=20)
    parser.add_argument("--burst", type=int, default=0, help="Sandboxes in the concurrent restore burst.")
    parser.add_argument("--burst-memory-mib", type=int, default=256)
    parser.add_argument("--burst-ballast-mib", type=int, default=64)
    parser.add_argument("--restore-cap", type=int, default=2,
                        help="The agent's restore concurrency cap (default 2).")
    parser.add_argument("--suspension-records", default="/var/lib/strato/vms/suspension-records",
                        help="The agent's suspension journal directory (<vm_storage_path>/suspension-records).")
    parser.add_argument("--timeout", type=int, default=600, help="Seconds to wait for each convergence.")
    parser.add_argument("--report", help="Write the measurements as JSON to this path.")
    parser.add_argument("--keep", action="store_true", help="Leave the sandboxes in place.")
    args = parser.parse_args(argv)
    if not args.origin:
        parser.error("--origin or ORIGIN is required")
    if not args.api_key:
        parser.error("--api-key or STRATO_API_KEY is required")
    if args.ballast_mib >= args.memory_mib or args.burst_ballast_mib >= args.burst_memory_mib:
        parser.error("the ballast must be smaller than the sandbox's memory")
    if args.burst < 0 or args.restore_cap < 1:
        parser.error("--burst must be >= 0 and --restore-cap >= 1")
    return args


def main(argv: list[str]) -> int:
    args = parse(argv)
    if os.geteuid() != 0:
        print("warning: not root; jailed Firecracker processes may be unreadable", file=sys.stderr)
    run = Run(args)
    try:
        run.single()
        if args.burst:
            run.burst()
    except Failure as failure:
        print(f"FAIL: {failure}", file=sys.stderr)
        return 1
    finally:
        try:
            if args.report:
                pathlib.Path(args.report).write_text(json.dumps(run.report, indent=2) + "\n")
        finally:
            run.cleanup()
    print(json.dumps(run.report, indent=2))
    print("PASS: STR-312")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
