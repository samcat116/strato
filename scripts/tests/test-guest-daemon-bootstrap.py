"""Execute a generated VM daemon installer with disposable files and fake HTTPS/systemd.

Usage: test-guest-daemon-bootstrap.py SCRIPT strato-guest-agent|strato-guest-identity

No production paths, network, credentials, or services are touched.
"""
import hashlib
import io
import json
import os
import pathlib
import re
import subprocess
import sys
import tarfile
import tempfile
from unittest.mock import patch

DAEMONS = {
    'strato-guest-agent': {
        'manifest': 'guest-agent-manifest.json',
        'units': ['strato-guest-agent.service'],
        'layout': {'guestAgentBinaryPath': 'strato-guest-agent', 'systemdUnitPath': 'strato-guest-agent.service'},
        'capability': 'guest_config_convergence',
    },
    'strato-guest-identity': {
        'manifest': 'guest-identity-manifest.json',
        'units': ['strato-guest-identity.socket', 'strato-guest-identity.service'],
        'layout': {'binaryPath': 'strato-guest-identity',
                   'systemdUnitPaths': ['strato-guest-identity.socket', 'strato-guest-identity.service']},
        'capability': None,
        'socket': '/run/spire/sockets/agent.sock',
    },
}
daemon = sys.argv[2]
spec = DAEMONS[daemon]
script = pathlib.Path(sys.argv[1]).read_text()
python_code = script.split("<<'STRATO_GUEST_DAEMON_PY'\n", 1)[1].split("\nSTRATO_GUEST_DAEMON_PY", 1)[0]
base = 'https://github.com/samcat116/strato/releases/'
modes = ['x86_64', 'aarch64', 'latest', 'checksum', 'unsupported', 'download', 'version', 'layout', 'missing-member', 'interrupt', 'service',
         'disk', 'disk-uppercase', 'disk-without-package', 'disk-checksum', 'disk-unmountable', 'disk-latest', 'disk-offline-without-package']
if spec['capability']:
    modes += ['capability', 'legacy-capability', 'malformed-capability']
if spec.get('socket'):
    modes += ['owned-socket', 'owned-dangling-socket', 'installed-again']
for mode in modes:
    with tempfile.TemporaryDirectory() as directory:
        arch = 'aarch64' if mode == 'aarch64' else 'x86_64'
        buffer = io.BytesIO()
        with tarfile.open(fileobj=buffer, mode='w:gz') as archive:
            members = [(daemon, b'fixture binary')] + [(unit, b'fixture ' + unit.encode()) for unit in spec['units']]
            for name, payload in members[:-1] if mode == 'missing-member' else members:
                member = tarfile.TarInfo(name)
                member.size = len(payload)
                archive.addfile(member, io.BytesIO(payload))
        artifact = buffer.getvalue()
        name = daemon + '-' + arch + '.tar.gz'
        layout = dict(spec['layout'])
        if mode == 'layout':
            layout[sorted(layout)[-1]] = 'wrong.service'
        manifest = {'schemaVersion': 1, 'version': 'v0.1.3', 'assets': [{
            'arch': arch, 'asset': name, 'url': base + 'download/v0.1.3/' + name,
            'sha256': '0' * 64 if mode == 'checksum' else hashlib.sha256(artifact).hexdigest(), **layout}]}
        if spec['capability']:
            manifest['capabilities'] = [] if mode == 'capability' else [spec['capability']]
        if mode == 'legacy-capability':
            del manifest['capabilities']
        elif mode == 'malformed-capability':
            manifest['capabilities'] = spec['capability']
        if mode == 'version':
            manifest['version'] = 'v0.1.1'
        disk = mode.startswith('disk')
        disk_label = 'CIDATA' if mode == 'disk-uppercase' else 'cidata'
        disk_has_package = disk and not mode.endswith('without-package')
        calls, urls, mounted = [], [], []
        def fetch(url, timeout):
            urls.append(url)
            if mode in ['download', 'disk', 'disk-uppercase', 'disk-offline-without-package']:
                raise OSError('fixture interrupted download')
            return io.BytesIO(json.dumps(manifest).encode() if url.endswith('.json') else artifact)
        def service(args, check):
            if args[0] == 'mount':
                assert args[1:5] == ['-t', 'iso9660', '-o', 'ro'] and args[5].endswith('/by-label/' + disk_label)
                if mode == 'disk-unmountable':
                    raise subprocess.CalledProcessError(32, args)
                mounted.append(args[6])
                if disk_has_package:
                    pathlib.Path(args[6], name).write_bytes(b'corrupt' if mode == 'disk-checksum' else artifact)
                return
            if args[0] == 'umount':
                mounted.remove(args[1])
                for entry in pathlib.Path(args[1]).iterdir():
                    entry.unlink()
                return
            if args[:2] == ['systemctl', 'is-active']:
                assert args[2:] == ['--quiet', spec['units'][0]]
                return subprocess.CompletedProcess(args, 0 if mode == 'installed-again' else 3)
            calls.append(args)
            if mode == 'service':
                raise subprocess.CalledProcessError(1, args)
        original_fsync = os.fsync
        def fsync(fd):
            if mode == 'interrupt':
                raise KeyboardInterrupt('fixture interrupted before publish')
            original_fsync(fd)
        code = python_code.replace("'/usr/local/bin/'", repr(directory + '/bin/')).replace(
            "'/etc/systemd/system/'", repr(directory + '/units/')).replace(
            "'/dev/disk/by-label/'", repr(directory + '/by-label/'))
        # The release's own checksums can't match the fixture.
        code, pins = re.subn(r"('(?:x86_64|aarch64)': )'[0-9a-f]{64}'",
                             lambda pin: pin.group(1) + repr(hashlib.sha256(artifact).hexdigest()), code)
        assert pins == 2, pins
        if mode == 'disk-latest':
            # What the installer has when another release than the pinned one is asked for.
            code = re.sub(r'pinned = \{.*\}', 'pinned = {}', code)
        if disk:
            pathlib.Path(directory, 'by-label').mkdir()
            pathlib.Path(directory, 'by-label', disk_label).symlink_to('/dev/null')
        if spec.get('socket'):
            assert repr(spec['socket']) in code
            owned = pathlib.Path(directory, 'agent.sock')
            code = code.replace(repr(spec['socket']), repr(str(owned)))
            if mode in ['owned-socket', 'installed-again']:
                owned.touch()
            elif mode == 'owned-dangling-socket':
                owned.symlink_to(directory + '/not-started-yet')
        selected = 'latest' if mode in ['latest', 'disk-latest'] else 'v0.1.3'
        failed = False
        with patch('platform.system', return_value='Linux'), patch('platform.machine', return_value='riscv64' if mode == 'unsupported' else arch), \
             patch('urllib.request.urlopen', side_effect=fetch), patch('subprocess.run', side_effect=service), \
             patch('os.fsync', side_effect=fsync), patch('sys.argv', ['installer', selected]):
            try:
                exec(compile(code, 'generated-installer', 'exec'), {})
            except SystemExit as exit:
                failed = exit.code != 0
            except (Exception, KeyboardInterrupt):
                failed = True
        owned_socket = mode.startswith('owned-')
        expected_success = mode in ['x86_64', 'aarch64', 'latest', 'installed-again'] or owned_socket or (
            disk and mode != 'disk-offline-without-package')
        assert failed != expected_success, mode
        files = [p for p in pathlib.Path(directory).rglob('*') if p.is_file()]
        assert not mounted, mode
        assert not any(p.name.startswith('.strato') for p in files), (mode, files)
        if expected_success:
            assert pathlib.Path(directory, 'bin', daemon).read_bytes() == b'fixture binary'
            assert sorted(p.name for p in pathlib.Path(directory, 'units').iterdir()) == sorted(spec['units'])
            # A program that owns the socket keeps it after a reboot too, when the
            # units would otherwise start before it.
            enable = [] if owned_socket else [['systemctl', 'enable', '--now'] + spec['units']]
            assert calls == [['systemctl', 'daemon-reload']] + enable
            if mode in ['disk', 'disk-uppercase']:
                # The point of the disk: no request at all.
                assert urls == [], urls
            else:
                assert urls[0] == base + ('latest/download/' if selected == 'latest' else 'download/v0.1.3/') + spec['manifest']
        elif mode != 'service':
            assert files == [], (mode, files)
            assert calls == [], mode
        print('PASS ' + mode)
# A guest without cloud-init must not reach any download or installation code.
result = subprocess.run(['/bin/sh', sys.argv[1]], env={'PATH': '/nonexistent'}, capture_output=True)
assert result.returncode != 0 and b'requires cloud-init' in result.stderr
print('PASS missing cloud-init')
