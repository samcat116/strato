#!/usr/bin/env python3
"""Compare three ways to restore many Firecracker microVMs from one snapshot.

  shared  every microVM loads the same memory file (what STR-273 proposes)
  copy    every microVM loads its own reflink copy (what Strato does today)
  uffd    a page server fills each microVM's memory through userfaultfd

usage: bench.py WORKDIR golden | run MODE N [burst] | jailed | hash
Each result is one JSON line on stdout. Only files under WORKDIR are touched.
"""
import concurrent.futures, hashlib, json, os, re, shutil, socket, subprocess, sys, time

W = os.path.abspath(sys.argv[1])
FC = '/usr/local/bin/firecracker'
JAILER = '/usr/local/bin/jailer'
BASE, VMSTATE = f'{W}/base/memory', f'{W}/base/vmstate'
READ_MB, WRITE_MB, GUEST_MB = 16, 4, 128
PAGES = READ_MB * 256
FLOOR_MB = 8192  # stop when the host has less than this available


def out(**k): print(json.dumps(k), flush=True)


def api(path, method, url, body):
    s = socket.socket(socket.AF_UNIX); s.settimeout(60)
    for _ in range(500):
        try: s.connect(path); break
        except (ConnectionRefusedError, FileNotFoundError): time.sleep(.01)
    d = json.dumps(body)
    s.sendall(f'{method} {url} HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: {len(d)}\r\n\r\n{d}'.encode())
    r = s.recv(65536).decode(); s.close()
    if ' 20' not in r[:14]: raise RuntimeError(f'{url}: {r}')


class VM:
    def __init__(self, name):
        self.dir = f'{W}/run/{name}'; os.makedirs(self.dir); self.sock = self.dir + '/api'; self.buf = b''
        self.p = subprocess.Popen([FC, '--api-sock', self.sock, '--id', name], cwd=self.dir, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=open(self.dir + '/err', 'wb'))
        os.set_blocking(self.p.stdout.fileno(), False)
        while not os.path.exists(self.sock): time.sleep(.001)

    def wait(self, pattern, timeout=60):
        end = time.time() + timeout
        while time.time() < end:
            try: self.buf += os.read(self.p.stdout.fileno(), 65536)
            except BlockingIOError: pass
            m = re.search(pattern, self.buf)
            if m: self.buf = self.buf[m.end():]; return m
            time.sleep(.0005)
        raise TimeoutError(f'{pattern} {self.buf[-300:]}')

    def cmd(self, line, pattern, timeout=60):
        self.p.stdin.write(line.encode() + b'\n'); self.p.stdin.flush(); return self.wait(pattern, timeout)

    def load(self, kind, path):
        """Milliseconds until the API answers, and until the guest does."""
        t = time.perf_counter()
        api(self.sock, 'PUT', '/snapshot/load', dict(snapshot_path=VMSTATE, resume_vm=True,
                                                     mem_backend=dict(backend_type=kind, backend_path=path)))
        a = time.perf_counter(); self.cmd('p', rb'OK p\r?\n'); return (a - t) * 1e3, (time.perf_counter() - t) * 1e3


def smaps(pid):
    return {l.split()[0][:-1]: int(l.split()[1]) for l in open(f'/proc/{pid}/smaps_rollup') if l.endswith('kB\n')}


def available_mb():
    return next(int(l.split()[1]) // 1024 for l in open('/proc/meminfo') if l.startswith('MemAvailable'))


CG = '/sys/fs/cgroup' + open('/proc/self/cgroup').read().strip().split('::')[1]


def cg_memory():
    """MB in this run's cgroup that the host can't simply drop, and page cache."""
    s = {l.split()[0]: int(l.split()[1]) >> 20 for l in open(CG + '/memory.stat')}
    return s['anon'] + s['kernel'], s['file']


def cg_read_mb():
    try: return sum(int(v) for v in re.findall(r'rbytes=(\d+)', open(CG + '/io.stat').read())) >> 20
    except FileNotFoundError: return None


def evict(path):
    """Drop one file from the page cache, without touching anyone else's."""
    fd = os.open(path, os.O_RDONLY); os.fsync(fd); os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED); os.close(fd)


def pct(a, p): a = sorted(a); return round(a[min(len(a) - 1, int(len(a) * p))], 2)


def expected(mb):
    h, m = 0, 2**64 - 1
    for i in range(0, mb * 131072, 64): h = (h * 31 + ((i * 0x9E3779B97F4A7C15 + 1) & m)) & m
    return f'{h:x}'.encode()


def golden():
    os.makedirs(W + '/base'); v = VM('golden')
    api(v.sock, 'PUT', '/machine-config', dict(vcpu_count=1, mem_size_mib=GUEST_MB))
    api(v.sock, 'PUT', '/boot-source', dict(kernel_image_path=W + '/vmlinux', initrd_path=W + '/guest.cpio',
                                            boot_args='console=ttyS0 reboot=k panic=1 quiet i8042.noaux i8042.nomux i8042.dumbkbd'))
    api(v.sock, 'PUT', '/actions', dict(action_type='InstanceStart')); v.wait(rb'READY (\w+)\r?\n')
    api(v.sock, 'PATCH', '/vm', dict(state='Paused'))
    api(v.sock, 'PUT', '/snapshot/create', dict(snapshot_type='Full', snapshot_path=VMSTATE, mem_file_path=BASE))
    v.p.kill(); v.p.wait(); os.chmod(BASE, 0o444); out(step='golden', memory_mb=os.stat(BASE).st_blocks >> 11)


def run(mode, n, burst):
    if available_mb() < FLOOR_MB + n * 45: sys.exit('not enough free memory')
    copies = [f'{W}/copies/{i}' for i in range(n)] if mode == 'copy' else []
    os.makedirs(W + '/copies', exist_ok=True)
    t = time.perf_counter()
    for c in copies: subprocess.check_call(['cp', '--reflink=auto', '--sparse=auto', BASE, c])
    copy_ms = (time.perf_counter() - t) * 1e3 / n
    for f in [BASE] + copies: evict(f)
    vms, handlers = [], []
    mem0, _ = cg_memory(); io0 = cg_read_mb()
    try:
        for i in range(n):
            v = VM(f'{mode}{i}'); vms.append(v); v.path = BASE if mode == 'shared' else copies[i] if copies else v.dir + '/uffd'
            if mode == 'uffd':
                h = subprocess.Popen([W + '/handler', v.path, BASE, v.dir + '/stats'], stdout=subprocess.PIPE,
                                     stderr=open(v.dir + '/handler-err', 'wb'))
                h.stdout.readline(); handlers.append(h)
        kind = 'Uffd' if mode == 'uffd' else 'File'
        t = time.perf_counter()
        with concurrent.futures.ThreadPoolExecutor(n if burst else 1) as pool:
            lat = list(pool.map(lambda v: v.load(kind, v.path), vms))
        wall = (time.perf_counter() - t) * 1e3
        want, reads, good = expected(READ_MB), [], True
        for v in vms:
            m = v.cmd(f'r {READ_MB}', rb'OK r (\w+) ([\d.]+)\r?\n'); good &= m[1] == want; reads.append(float(m[2]) * 1e3 / PAGES)
        clean = [smaps(v.p.pid) for v in vms]; clean_mem, _ = cg_memory()
        for i, v in enumerate(vms): v.cmd(f'w {WRITE_MB} {0xABC000 + i:x}', rb'OK w [\d.]+\r?\n')
        dirty = [smaps(v.p.pid) for v in vms]; dirty_mem, cache = cg_memory(); io1 = cg_read_mb()
        isolated = None
        if n > 1:
            def count(i, j): return int(vms[i].cmd(f'f {0xABC000 + j:x}', rb'OK f (\d+)\r?\n')[1])
            isolated = all(count(i, i) == WRITE_MB * 131072 and count(i, (i + 1) % n) == 0 for i in (0, n - 1))
        for v in vms: v.p.kill(); v.p.wait()
        for h in handlers: h.wait(30)
        st = [json.load(open(v.dir + '/stats')) for v in vms] if handlers else []
        mean = lambda a: round(sum(x['Pss'] for x in a) / n / 1024, 1)
        out(step='run', mode=mode, n=n, burst=burst, copy_ms_each=round(copy_ms, 2) if copies else 0,
            load_ms_p50=pct([a for a, _ in lat], .5), load_ms_p95=pct([a for a, _ in lat], .95),
            answer_ms_p50=pct([b for _, b in lat], .5), answer_ms_p95=pct([b for _, b in lat], .95), all_restored_ms=round(wall, 1),
            page_us_first_vm=round(reads[0], 2), page_us_p50=pct(reads, .5), page_us_p95=pct(reads, .95),
            pss_mb_read=mean(clean), pss_mb_written=mean(dirty), pinned_mb_read=clean_mem - mem0, pinned_mb_written=dirty_mem - mem0,
            cache_mb=cache, disk_read_mb=io1 - io0 if io0 is not None else None, content_ok=good, isolated=isolated,
            server_faults=sum(x['faults'] for x in st), server_cpu_ms=round(sum(x['cpu_ms'] for x in st)),
            server_copy_us_p50=pct([x['copy_p50_us'] for x in st], .5) if st else None,
            server_copy_us_p99=pct([x['copy_p99_us'] for x in st], .5) if st else None, host_available_mb=available_mb())
    finally:
        for p in [v.p for v in vms] + handlers:
            if p.poll() is None: p.kill(); p.wait()


def jailed():
    """The production shape: jailed as another uid, loading a root-owned read-only hard link."""
    chroot, name, uid = W + '/jail', 'bench-jail', 64999
    root = f'{chroot}/firecracker/{name}/root'; os.makedirs(chroot)
    p = subprocess.Popen([JAILER, '--id', name, '--exec-file', FC, '--uid', str(uid), '--gid', str(uid), '--chroot-base-dir', chroot,
                          '--', '--api-sock', '/api'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        while not os.path.exists(root + '/api'):
            if p.poll() is not None: raise RuntimeError(p.stdout.read())
            time.sleep(.01)
        shutil.copy(VMSTATE, root + '/vmstate'); os.chown(root + '/vmstate', uid, uid); os.link(BASE, root + '/memory')
        api(root + '/api', 'PUT', '/snapshot/load', dict(snapshot_path='/vmstate', resume_vm=True,
                                                         mem_backend=dict(backend_type='File', backend_path='/memory')))
        st = os.stat(root + '/memory'); out(step='jailed', ok=True, owner=st.st_uid, mode=oct(st.st_mode & 0o777), links=st.st_nlink)
    finally: p.kill(); p.wait()


shutil.rmtree(W + '/run', ignore_errors=True); shutil.rmtree(W + '/copies', ignore_errors=True); shutil.rmtree(W + '/jail', ignore_errors=True)
step = sys.argv[2]
if step == 'golden': golden()
elif step == 'run': run(sys.argv[3], int(sys.argv[4]), 'burst' in sys.argv)
elif step == 'jailed': jailed()
elif step == 'hash': out(step='hash', sha256=hashlib.sha256(open(BASE, 'rb').read()).hexdigest())
