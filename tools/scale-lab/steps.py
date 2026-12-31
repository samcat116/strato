"""Idle load at growing fleet sizes:  steps.py <seconds each> <size> [size ...]"""
from lab import *
sec = int(sys.argv[1])
for n in map(int, sys.argv[2:]):
    t = time.monotonic(); before = online()
    sh("./f", "start", str(int(sh("./f", "count") or 0) + 1), str(n), os.environ.get("JOIN_RATE", "20"))
    while online() < n and time.monotonic() - t < 180: time.sleep(1)
    print(f"-- {before} -> {online()} online after {time.monotonic() - t:.0f} s"); time.sleep(int(os.environ.get("SETTLE", "20")))
    show(window(sec, f"idle {n}", top=int(os.environ.get("TOP", "0"))))
