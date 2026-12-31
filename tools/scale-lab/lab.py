import sys, os; sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import urllib.request, subprocess, threading, statistics as st
from api import *
BOXES = ["control-plane", "db", "envoy", "valkey", "fleet"]
def sh(*a, inp=None): return subprocess.run(a, input=inp, capture_output=True, text=True, cwd=ROOT, check=True).stdout
def sql(q): return [l.split("\t") for l in sh("docker", "compose", "exec", "-T", "db", "psql", "-U", "strato", "-d", "strato", "-qAtX", "-F", "\t", "-v", "ON_ERROR_STOP=1", inp=q).splitlines()]
def one(q): return sql(q)[0][0]
CG = """if [ -f /sys/fs/cgroup/cpu.stat ]; then awk '/^usage_usec/{print $2*1000}' /sys/fs/cgroup/cpu.stat; awk '/^(anon|kernel) /{s+=$2} END{print s}' /sys/fs/cgroup/memory.stat
else cat /sys/fs/cgroup/cpuacct/cpuacct.usage; awk '/^total_rss /{print $2}' /sys/fs/cgroup/memory/memory.stat; fi"""
def box(name, out):
    t = sh("docker", "compose", "exec", "-T", "-u", "0", name, "sh", "-c", CG).split()
    out[name] = dict(t=time.monotonic(), cpu=float(t[0]) / 1e9, mem=float(t[1]) / 2**20)
def boxes():
    out = {}; ts = [threading.Thread(target=box, args=(b, out)) for b in BOXES]
    [t.start() for t in ts]; [t.join() for t in ts]; return out
def pct(v, p): v = sorted(v); return round(v[min(len(v) - 1, int(len(v) * p))] * 1000, 1) if v else None
class Probe:
    """Asks the API small questions, the lists only every 5 seconds. Shows what a person at the web UI would feel."""
    PATHS = {"/health/live": .5, "/health/ready": .5, "/api/agents?limit=25": 5, "/api/vms?limit=25&cursor=": 5}
    def __enter__(s):
        s.lat = {p: [] for p in s.PATHS}; s.bad = []; s.go = True; s.stop = threading.Event()
        s.ts = [threading.Thread(target=s.run, args=(p,), daemon=True) for p in s.PATHS]; [t.start() for t in s.ts]; return s
    def run(s, p):
        while s.go:
            try:
                c, _, d = call("GET", p, timeout=60); s.lat[p].append(d)
                if c >= 300: s.bad.append((p, c))
            except Exception as e: s.bad.append((p, type(e).__name__))
            s.stop.wait(s.PATHS[p])
    def __exit__(s, *a): s.go = False; s.stop.set(); [t.join(60) for t in s.ts]
    def report(s): return {**{p: dict(n=len(v), p50=pct(v, .5), p95=pct(v, .95), max=pct(v, 1)) for p, v in s.lat.items()}, "bad": len(s.bad), "bad_first": s.bad[:3]}
def envoy():
    """Connections and requests from Envoy to the control plane; Envoy refuses more than 1,024 of each by default."""
    want = ("upstream_cx_active", "upstream_cx_overflow", "upstream_rq_active", "upstream_rq_pending_overflow", "upstream_cx_connect_fail"); r = {}
    with urllib.request.urlopen(f"http://127.0.0.1:{os.environ.get('ENVOY_STATS_PORT', '19902')}/stats/prometheus", timeout=30) as f:
        for l in f.read().decode().splitlines():
            for w in want:
                if l.startswith(f"envoy_cluster_{w}{{") and "control_plane_upstream" in l: r[w] = int(float(l.split()[-1]))
    return r
def online(): return int(one("select count(*) from agents where status='online' and last_heartbeat > now() - interval '60 seconds'"))
PG = "select sum(calls)::bigint, sum(total_exec_time), sum(rows)::bigint from pg_stat_statements"
def window(seconds, label, top=0, during=None):
    """Load over a quiet or busy period of time."""
    a, pa = boxes(), sql(PG)[0]; sql("select pg_stat_statements_reset()") if top else None
    if top: pa = ["0", "0", "0"]
    busy = []
    stop = threading.Event()
    def sample():
        while not stop.is_set():
            busy.append(int(one("select count(*) from pg_stat_activity where state='active' and backend_type='client backend' and pid<>pg_backend_pid()"))); stop.wait(1)
    with Probe() as p:
        t = threading.Thread(target=sample); t.start()
        if during: during()
        else: time.sleep(seconds)
        stop.set(); t.join()
    pb, b = sql(PG)[0], boxes(); dt = b["db"]["t"] - a["db"]["t"]
    r = dict(label=label, seconds=round(dt, 1), agents_online=online(), vms=int(one("select count(*) from vms")),
             cores={k: round((b[k]["cpu"] - (a[k]["cpu"] if a[k]["cpu"] <= b[k]["cpu"] else 0)) / (b[k]["t"] - a[k]["t"]), 3) for k in BOXES}, mib={k: round(b[k]["mem"]) for k in BOXES},
             sql_per_s=round((int(pb[0]) - int(pa[0])) / dt), sql_busy=round((float(pb[1]) - float(pa[1])) / 1000 / dt, 3),
             sql_active=dict(mean=round(st.mean(busy), 1), max=max(busy)), envoy=envoy(), api=p.report())
    if top: r["top_sql"] = [dict(calls_s=round(int(c) / dt, 1), ms=float(m), total=float(t), q=q) for c, m, t, q in sql(
        f"select calls, round(mean_exec_time::numeric,2), round(total_exec_time::numeric), left(regexp_replace(regexp_replace(query,'\\s+',' ','g'),'^SELECT .* FROM','SELECT .. FROM'),230) from pg_stat_statements order by total_exec_time desc limit {top}")]
    with open(ROOT / "state/results.jsonl", "a") as f: f.write(json.dumps(r) + "\n")
    return r
def show(r):
    a = r["api"]
    print(f"{r['label']:<26} online {r['agents_online']:>5} vms {r['vms']:>6} | cores " + " ".join(f"{k} {v}" for k, v in r["cores"].items()) +
          f" | MiB cp {r['mib']['control-plane']} db {r['mib']['db']} fleet {r['mib']['fleet']} | sql/s {r['sql_per_s']} busy {r['sql_busy']} active max {r['sql_active']['max']} | envoy {r['envoy']}" +
          " | ms p50/p95/max " + " ".join(f"{k.split('?')[0]} {v['p50']}/{v['p95']}/{v['max']}" for k, v in a.items() if k.startswith("/")) + f" | failed {a['bad']} {a['bad_first'] or ''}", flush=True)
    for q in r.get("top_sql", []): print(f"    {q['total']:>8.0f} ms total {q['calls_s']:>8}/s {q['ms']:>8} ms  {q['q']}")
