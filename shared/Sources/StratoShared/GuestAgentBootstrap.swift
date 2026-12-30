import Foundation

/// The release package of one of Strato's VM daemons. The host fetches it and
/// puts it on the VM's seed disk, so that a VM without internet access can
/// install the daemon too.
public struct GuestDaemonPackage: Sendable, Equatable {
    public let daemon: String
    public let release: String
    /// SHA-256 of the package, by architecture as the release names it.
    let sha256: [String: String]

    public init(daemon: String, release: String, sha256: [String: String]) {
        self.daemon = daemon
        self.release = release
        self.sha256 = sha256
    }

    public struct Asset: Sendable, Equatable {
        /// The name in the release, and on the seed disk.
        public let fileName: String
        public let url: String
        public let sha256: String
    }

    public func asset(for architecture: CPUArchitecture) -> Asset? {
        let name: String
        switch architecture {
        case .x86_64: name = "x86_64"
        case .arm64: name = "aarch64"
        default: return nil
        }
        guard let sha256 = sha256[name] else { return nil }
        let fileName = "\(daemon)-\(name).tar.gz"
        return Asset(
            fileName: fileName, url: "\(GuestDaemonInstaller.releases)download/\(release)/\(fileName)",
            sha256: sha256)
    }
}

/// First-boot installation only. Updating this pin affects new VMs, never software
/// already installed in a tenant's OS. The release manifest selects the native arch.
public enum GuestAgentBootstrap {
    // Publish this release from the STR-91 implementation before deploying wire v70.
    public static let defaultRelease = "v0.1.3"
    public static let guestConfigCapability = "guest_config_convergence"
    /// The checksums are those of the release's `guest-agent-manifest.json`.
    public static let package = GuestDaemonPackage(
        daemon: "strato-guest-agent", release: defaultRelease,
        sha256: [
            "x86_64": "2abfa1f31e2dca457bd371a5b1c88ffc94908b18dc5d82f3941eadac73618b9a",
            "aarch64": "d8fba7ddc23e62093e6a9556b3d00c5ce3f4fd6fe06886ba6bfc77a63f2864ed",
        ])

    public static func installScript(release: String = defaultRelease) -> String {
        GuestDaemonInstaller(
            package: package,
            label: "Strato guest agent",
            manifest: "guest-agent-manifest.json",
            notice: "STRATO GUEST AGENT OPT-IN: installs an exec-capable ROOT daemon.",
            units: ["strato-guest-agent.service"],
            layout: [
                "'guestAgentBinaryPath': 'strato-guest-agent'",
                "'systemdUnitPath': 'strato-guest-agent.service'",
            ],
            requiredCapability: guestConfigCapability,
            socketPath: nil,
            outcome: "root exec daemon enabled"
        ).script(release: release)
    }
}

/// First-boot installation of the identity forwarder (STR-172). The script
/// carries no credential and names no identity: the daemon it installs fetches
/// those from the host over vsock, for as long as the host offers them.
public enum GuestIdentityBootstrap {
    // Publish this release from the STR-172 implementation before any VM opts in.
    public static let defaultRelease = "v0.1.3"
    /// The checksums are those of the release's `guest-identity-manifest.json`.
    public static let package = GuestDaemonPackage(
        daemon: "strato-guest-identity", release: defaultRelease,
        sha256: [
            "x86_64": "1aef559af328209b0f74f1b88fe4e4add1173c97d8d3120adf2f924c5590dfd1",
            "aarch64": "c917c82a45c12382507888e6d10b600d10609a59ddc8d50c0f37b595a379c7a4",
        ])

    public static func installScript(release: String = defaultRelease) -> String {
        GuestDaemonInstaller(
            package: package,
            label: "Strato guest identity",
            manifest: "guest-identity-manifest.json",
            notice: "STRATO GUEST IDENTITY OPT-IN: installs an unprivileged SPIFFE Workload API forwarder.",
            units: ["strato-guest-identity.socket", "strato-guest-identity.service"],
            layout: [
                "'binaryPath': 'strato-guest-identity'",
                "'systemdUnitPaths': ['strato-guest-identity.socket', 'strato-guest-identity.service']",
            ],
            requiredCapability: nil,
            socketPath: "/run/spire/sockets/agent.sock",
            outcome: "Workload API at /run/spire/sockets/agent.sock"
        ).script(release: release)
    }
}

/// Renders the cloud-init script that installs one of Strato's VM daemons from
/// a checksummed release, taken from the VM's seed disk or else downloaded.
/// Every property is platform-authored and trusted.
struct GuestDaemonInstaller {
    static let releases = "https://github.com/samcat116/strato/releases/"

    let package: GuestDaemonPackage
    let label: String
    let manifest: String
    let notice: String
    let units: [String]
    /// Python dict entries the manifest's asset must match exactly.
    let layout: [String]
    let requiredCapability: String?
    /// The socket the daemon serves, if another program could own it. When one
    /// does at installation, the units stay disabled. Their own check cannot
    /// decide that later: /run is empty at boot, and they start first.
    let socketPath: String?
    let outcome: String

    func script(release: String) -> String {
        // The selector is platform-authored, but refuse shell metacharacters even
        // when a persisted metadata document came from an untrusted peer.
        guard !release.isEmpty,
            release.utf8.allSatisfy({ byte in
                (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                    || [45, 46, 95].contains(byte)
            })
        else { return "#!/bin/sh\necho 'Invalid \(label) release selector' >&2\nexit 1\n" }
        let capabilityCheck =
            requiredCapability.map { capability in
                """

                    capabilities = manifest.get('capabilities')
                    if not isinstance(capabilities, list) or '\(capability)' not in capabilities:
                        raise ValueError('\(label) release does not support \(capability)')
                """
            } ?? ""
        let ownershipCheck =
            socketPath.map { path in
                """

                    # Its own socket counts as free: this script may be run again.
                    if os.path.lexists('\(path)') and subprocess.run(['systemctl', 'is-active', '--quiet', units[0]], check=False).returncode != 0:
                        print('\(label) is installed but not enabled: another program in this VM owns \(path)')
                        raise SystemExit(0)
                """
            } ?? ""
        // The seed disk carries the pinned release only.
        let pins = release == package.release ? package.sha256 : [:]
        let pinList = pins.sorted { $0.key < $1.key }.map { "'\($0.key)': '\($0.value)'" }.joined(separator: ", ")
        let unitList = units.map { "'\($0)'" }.joined(separator: ", ")
        return """
            #!/bin/sh
            # \(notice)
            # Inspect this script in /var/lib/cloud/instance/user-data.txt.
            # Requires Linux, cloud-init, Python 3 and systemd.
            # Installs from this VM's setup disk, or else downloads from github.com.
            # No automatic updates: the selected release is installed at first boot only.
            set -eu
            command -v cloud-init >/dev/null || { echo '\(label) requires cloud-init' >&2; exit 1; }
            command -v systemctl >/dev/null || { echo '\(label) requires systemd' >&2; exit 1; }
            python3 - '\(release)' <<'STRATO_GUEST_DAEMON_PY'
            import hashlib, json, os, platform, re, shutil, subprocess, sys, tarfile, tempfile, urllib.request
            release = sys.argv[1]
            daemon = '\(package.daemon)'
            units = [\(unitList)]
            layout = {\(layout.joined(separator: ", "))}
            pinned = {\(pinList)}
            arch = {'x86_64': 'x86_64', 'aarch64': 'aarch64', 'arm64': 'aarch64'}.get(platform.machine())
            if platform.system() != 'Linux' or arch is None:
                raise SystemExit('Unsupported \(label) OS/architecture: ' + platform.machine())
            base = '\(Self.releases)'
            expected_name = daemon + '-' + arch + '.tar.gz'
            manifest_url = base + ('latest/download/' if release == 'latest' else 'download/' + release + '/') + '\(manifest)'
            def download(url, target, limit):
                if not url.startswith('https://'):
                    raise ValueError('\(label) downloads require HTTPS')
                with urllib.request.urlopen(url, timeout=60) as response, open(target, 'wb') as output:
                    total = 0
                    while True:
                        chunk = response.read(65536)
                        if not chunk:
                            break
                        total += len(chunk)
                        if total > limit:
                            raise ValueError('\(label) download exceeded size limit')
                        output.write(chunk)
            def digest_of(path):
                with open(path, 'rb') as source:
                    return hashlib.file_digest(source, 'sha256').hexdigest() if hasattr(hashlib, 'file_digest') else hashlib.sha256(source.read()).hexdigest()
            def copy_from_setup_disk(target):
                # The host puts the package on the disk that cloud-init reads its settings from.
                for label in ('cidata', 'CIDATA'):
                    device = '/dev/disk/by-label/' + label
                    if arch not in pinned or not os.path.exists(device):
                        continue
                    mount = tempfile.mkdtemp(prefix=daemon + '-disk-')
                    try:
                        subprocess.run(['mount', '-t', 'iso9660', '-o', 'ro', device, mount], check=True)
                        try:
                            shutil.copyfile(os.path.join(mount, expected_name), target)
                        finally:
                            subprocess.run(['umount', mount], check=False)
                        if digest_of(target) == pinned[arch]:
                            return True
                        print('\(label) on the setup disk failed SHA-256 verification')
                    except (OSError, subprocess.CalledProcessError) as error:
                        print('\(label) is not on the setup disk: ' + str(error))
                    finally:
                        try:
                            os.rmdir(mount)
                        except OSError:
                            pass
                return False
            def download_release(archive, work):
                manifest_path = os.path.join(work, 'manifest.json')
                download(manifest_url, manifest_path, 1048576)
                with open(manifest_path) as source:
                    manifest = json.load(source)
                if manifest.get('schemaVersion') != 1:
                    raise ValueError('Unsupported \(label) manifest schema')
                if release != 'latest' and manifest.get('version') != release:
                    raise ValueError('\(label) manifest does not match selected release')\(capabilityCheck)
                assets = [a for a in manifest['assets'] if a['arch'] == arch]
                if len(assets) != 1:
                    raise ValueError('Manifest must contain exactly one native \(label) artifact')
                asset = assets[0]
                expected_url = base + 'download/' + manifest['version'] + '/' + expected_name
                if asset['asset'] != expected_name or asset['url'] != expected_url:
                    raise ValueError('Manifest artifact does not belong to the selected \(label) release')
                if not re.fullmatch('[a-fA-F0-9]{64}', asset['sha256']):
                    raise ValueError('Invalid \(label) SHA-256')
                if any(asset.get(key) != value for key, value in layout.items()):
                    raise ValueError('Unsupported \(label) archive layout')
                download(asset['url'], archive, 134217728)
                if digest_of(archive) != asset['sha256'].lower():
                    raise ValueError('\(label) SHA-256 verification failed')
                return manifest['version']
            with tempfile.TemporaryDirectory(prefix=daemon + '-') as work:
                archive = os.path.join(work, 'daemon.tar.gz')
                version = release if copy_from_setup_disk(archive) else download_release(archive, work)
                # Extract only the expected regular files, never archive paths or links.
                files = [(daemon, '/usr/local/bin/' + daemon, 0o755)]
                files += [(unit, '/etc/systemd/system/' + unit, 0o644) for unit in units]
                with tarfile.open(archive, 'r:gz') as bundle:
                    staged = []
                    try:
                        for name, target, mode in files:
                            members = [m for m in bundle.getmembers() if m.name == name]
                            if len(members) != 1 or not members[0].isfile() or members[0].size > 67108864:
                                raise ValueError('\(label) archive member must be a bounded regular file')
                            os.makedirs(os.path.dirname(target), exist_ok=True)
                            fd, stage = tempfile.mkstemp(prefix='.' + daemon + '-', dir=os.path.dirname(target))
                            staged.append((stage, target))
                            with os.fdopen(fd, 'wb') as output, bundle.extractfile(members[0]) as source:
                                shutil.copyfileobj(source, output)
                                output.flush()
                                os.fsync(output.fileno())
                            os.chmod(stage, mode)
                        for stage, target in staged:
                            os.replace(stage, target)
                    finally:
                        for stage, target in staged:
                            if os.path.exists(stage):
                                os.unlink(stage)
                subprocess.run(['systemctl', 'daemon-reload'], check=True)\(ownershipCheck)
                subprocess.run(['systemctl', 'enable', '--now'] + units, check=True)
                print('Installed \(label) ' + version + ' (' + arch + '); \(outcome)')
            STRATO_GUEST_DAEMON_PY
            """ + "\n"
    }
}
