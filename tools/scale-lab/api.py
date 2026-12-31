import json, os, pathlib, time, urllib.request, urllib.error, http.client
ROOT = pathlib.Path(__file__).resolve().parent
PORT = int(os.environ.get("STRATO_PORT", "18080"))
TOKEN = (ROOT / "state/token").read_text().strip()
def call(method, path, body=None, timeout=120, conn=None, token=True):
    """Returns (status, answer, seconds)."""
    c = conn or http.client.HTTPConnection("127.0.0.1", PORT, timeout=timeout)
    h = {"Authorization": "Bearer " + TOKEN, "Content-Type": "application/json"}
    if not token: del h["Authorization"]
    t = time.monotonic()
    c.request(method, path, None if body is None else json.dumps(body), h)
    r = c.getresponse(); data = r.read(); dt = time.monotonic() - t
    if conn is None: c.close()
    try: data = json.loads(data) if data else None
    except ValueError: data = data.decode(errors="replace")
    return r.status, data, dt
def ok(method, path, body=None):
    s, d, _ = call(method, path, body)
    if s >= 300: raise SystemExit(f"{method} {path}: {s} {d}")
    return d
def every(path):
    out, off = [], 0; sep = "&" if "?" in path else "?"
    while True:
        page = ok("GET", f"{path}{sep}limit=500&offset={off}")
        items = page["items"] if isinstance(page, dict) else page
        out += items
        if isinstance(page, list) or len(items) < 500: return out
        off += 500
