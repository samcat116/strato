"""workload.py setup            project, network, security group, image
workload.py create <vms> <at once> [networks]   create VMs through the API and wait for them
workload.py start <at once>      start all VMs
workload.py delete               delete all VMs through the API and wait"""
from lab import *
import http.client, queue
ST = ROOT / "state/workload.json"
PENDING = "select count(*) from vms where observed_generation < generation and coalesce(failed_generation, -1) < generation"
def setup():
    if ST.exists():
        w = json.loads(ST.read_text())
        if call("GET", "/api/projects/" + w["project"])[0] == 200: return w
    p = every("/api/projects")[0]["id"]
    sites = [x["id"] for x in every("/api/sites")]
    net = [ok("POST", "/api/networks", {"name": f"scale-{i}", "projectId": p, "subnet": f"10.{64+i}.0.0/16", "siteId": sites[i % len(sites)], "externalAccess": False,
              "metadataEnabled": False, "resolverEnabled": False})["id"] for i in range(20)]
    # As after an ordinary enrollment, every site gets a network controller.
    for s, a in sql("select site_id, min(id::text) from agents where status='online' group by 1"): ok("PUT", "/api/sites/" + s, {"networkControllerAgentId": a})
    sg = ok("POST", "/api/security-groups", {"name": "scale", "projectId": p})["id"]
    img = ok("POST", f"/api/projects/{p}/images", {"name": "disk", "description": "", "sourceURL": "http://files/disk.img"})["id"]
    for _ in range(60):
        i = ok("GET", f"/api/projects/{p}/images/{img}")
        if i["status"] == "ready": break
        time.sleep(1)
    else: raise SystemExit(f"image: {i}")
    w = dict(project=p, networks=net, sg=sg, image=img); ST.write_text(json.dumps(w)); return w
def parallel(jobs, workers):
    q = queue.SimpleQueue(); [q.put(j) for j in jobs]; lat, bad = [], []
    def run():
        c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=300)
        while True:
            try: m, path, body = q.get_nowait()
            except queue.Empty: return
            try:
                s, d, t = call(m, path, body, conn=c); lat.append(t)
                if s >= 300: bad.append((s, str(d)[:200]))
            except Exception as e: bad.append((0, repr(e))); c.close()
    t0 = time.monotonic(); ts = [threading.Thread(target=run) for _ in range(workers)]; [t.start() for t in ts]; [t.join() for t in ts]
    return lat, bad, time.monotonic() - t0
def settle(done, limit=float(os.environ.get("LIMIT", "600"))):
    """Seconds until half, 90 %, 99 % and all of what is left now is done."""
    t = time.monotonic(); first = n = int(one(done)); marks = {"left at the last answer": first}
    while time.monotonic() - t < limit:
        for m in (.5, .9, .99, 1):
            if n <= first * (1 - m) and m not in marks: marks[m] = round(time.monotonic() - t, 1)
        if n == 0: return marks
        time.sleep(.3); n = int(one(done))
    return {**marks, f"left after {limit:.0f} s": n}
def summary(what, n, lat, bad, dt):
    print(f"{what} {n}: {n/dt:.1f}/s, request ms p50 {pct(lat,.5)} p95 {pct(lat,.95)} max {pct(lat,1)}, refused {len(bad)} {bad[:2] or ''}", flush=True)
if __name__ == "__main__":
    w = setup()
    if sys.argv[1] == "create":
        n, k = int(sys.argv[2]), int(sys.argv[3]); spread = int(sys.argv[4]) if len(sys.argv) > 4 else 20; tag = os.urandom(3).hex()
        body = lambda i: {"name": f"vm-{tag}-{i}", "projectId": w["project"], "imageId": w["image"], "networkId": w["networks"][i % spread], "securityGroupIds": [w["sg"]], "metadataSource": "iso", "cpu": 1, "memory": 2**30, "disk": 2 * 2**30}
        res = {}
        def go(): res["r"] = parallel([("POST", "/api/vms", body(i)) for i in range(n)], k); res["s"] = settle(PENDING)
        r = window(0, f"create {n} vms, {k} at once, {spread} networks", top=int(os.environ.get("TOP", "0")), during=go)
        summary("create", n, *res["r"]); print("  settling, seconds:", res["s"]); show(r)
        print("  states", sql("select status, count(*) from vms group by 1"))
    elif sys.argv[1] == "start":
        ids = [r[0] for r in sql("select id from vms where desired_status = 'Shutdown' and status <> 'Error'")]; res = {}
        def go(): res["r"] = parallel([("POST", f"/api/vms/{i}/start", None) for i in ids], int(sys.argv[2])); res["s"] = settle(PENDING)
        r = window(0, f"start {len(ids)} vms", top=int(os.environ.get("TOP", "0")), during=go); summary("start", len(ids), *res["r"]); print("  settling, seconds:", res["s"]); show(r)
        print("  states", sql("select status, count(*) from vms group by 1"))
    elif sys.argv[1] == "delete":
        ids = [r[0] for r in sql("select id from vms")]; res = {}
        def go(): res["r"] = parallel([("DELETE", f"/api/vms/{i}", None) for i in ids], 16); res["s"] = settle("select count(*) from vms")
        r = window(0, f"delete {len(ids)} vms", during=go); summary("delete", len(ids), *res["r"]); print("  gone, seconds:", res["s"]); show(r)
