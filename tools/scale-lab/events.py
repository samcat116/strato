"""events.py ring [rules]      change a firewall rule that every agent has to fetch
events.py restart           restart the control plane; how long until every agent is back
events.py crash <n>         kill n agents without a goodbye; how long until they show as offline
events.py valkey <sec>      stop Valkey for that long, then see that the fleet is still there
events.py resolver          from now on every agent counts as able to run the DNS resolver, as real hosts do"""
from lab import *
def built():
    """Desired states that the control plane has put together so far: one read-only transaction each."""
    return int(one("select coalesce(sum(calls),0)::bigint from pg_stat_statements where query like 'SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY%'"))
def wait(cond, limit=float(os.environ.get("LIMIT", "300"))):
    t = time.monotonic(); marks = {}
    while time.monotonic() - t < limit:
        f = cond()
        for m in (.5, .9, .99, 1):
            if f >= m and m not in marks: marks[m] = round(time.monotonic() - t, 1)
        if f >= 1: break
        time.sleep(.2)
    return marks
w = json.loads((ROOT / "state/workload.json").read_text()) if (ROOT / "state/workload.json").exists() else None
n = online(); cmd = sys.argv[1]; res = {}
if cmd == "ring":
    k = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    def go():
        base = built(); t = time.monotonic()
        for i in range(k):
            s, d, dt = call("POST", f"/api/security-groups/{w['sg']}/rules", {"direction": "ingress", "ethertype": "ipv4", "protocolName": "tcp", "portRangeMin": 1000 + int(time.time() * 10) % 60000, "portRangeMax": 65535})
            if s >= 300: raise SystemExit(f"{s} {d}")
        res["post"] = round(time.monotonic() - t, 2); res["w"] = wait(lambda: (built() - base) / n)
    r = window(0, f"ring {k} rules", top=int(os.environ.get("TOP", "0")), during=go)
    print(f"{k} rule(s) posted in {res['post']} s; agents whose state was put together again, seconds after that: {res['w']}")
elif cmd == "restart":
    def go():
        t0 = one("select now()"); sh("docker", "compose", "restart", "-t", "60", "control-plane"); res["down"] = 0
        res["w"] = wait(lambda: int(one(f"select count(*) from agents where status='online' and update_target_registered_at is not distinct from update_target_registered_at and protocol_session_id is not null and last_heartbeat > '{t0}'::timestamptz + interval '3 seconds' and available_disk > 0")) / n)
    t = time.monotonic(); r = window(0, "restart", top=int(os.environ.get("TOP", "0")), during=go); print("agents back and heard from, seconds after the restart command returned:", res["w"], "whole test", round(time.monotonic() - t))
elif cmd == "valkey":
    k = int(sys.argv[2]); low = []
    def go():
        sh("docker", "compose", "stop", "valkey"); t = time.monotonic()
        while time.monotonic() - t < k: low.append(int(one("select count(*) from agents where status='online'"))); time.sleep(1)
        sh("docker", "compose", "start", "valkey"); t = time.monotonic()
        while time.monotonic() - t < 60: low.append(int(one("select count(*) from agents where status='online'"))); time.sleep(1)
    r = window(0, f"valkey away {k} s", during=go); print(f"agents shown as online: {n} before, at least {min(low)} during, {low[-1]} a minute after")
elif cmd == "resolver":
    sql("""create or replace function scale_resolver() returns trigger language plpgsql as $$ begin new.resolver_capable := true; return new; end $$;
create or replace trigger scale_resolver before insert or update on agents for each row execute function scale_resolver(); update agents set updated_at = updated_at;""")
    print("agents that can run the resolver:", one("select count(*) from agents where resolver_capable")); sys.exit()
elif cmd == "crash":
    k = int(sys.argv[2])
    def go():
        sh("./f", "kill", str(n - k + 1), str(n)); res["w"] = wait(lambda: (n - int(one("select count(*) from agents where status='online'"))) / k)
    r = window(0, f"crash {k}", during=go); print(f"shown as offline, seconds after the crash: {res['w']}")
show(r)
