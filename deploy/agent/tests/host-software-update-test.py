#!/usr/bin/env python3
"""Update copies of the real pins from a made-up GitHub."""
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import re
import shutil
import sys
import tarfile
import tempfile
import unittest
import urllib.error
import zipfile

ROOT = Path(__file__).resolve().parents[3]
sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location("updater", ROOT / "deploy/agent/update-host-software.py")
updater = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(updater)


def archive(name, member):
    data = io.BytesIO()
    if name.endswith(".zip"):
        with zipfile.ZipFile(data, "w") as file:
            file.writestr(member, name)
    else:
        with tarfile.open(fileobj=data, mode="w:gz") as file:
            content = name.encode()
            info = tarfile.TarInfo(member)
            info.size = len(content)
            file.addfile(info, io.BytesIO(content))
    return data.getvalue()


class GitHub:
    """Serves the releases of one piece of software."""

    def __init__(self, identifier, versions):
        self.software = updater.SOFTWARE[identifier]
        self.releases = [{"tag_name": v, "draft": False, "prerelease": False} for v in versions]
        self.files = {}
        self.digests = {}
        self.fetched = []

    def publish(self, version):
        """The assets and checksums of a version, given as install.sh writes it."""
        sums = {}
        for uname, go in updater.ARCHITECTURES:
            names = {"version": version, "go": go, "uname": uname}
            asset = self.software["asset"].format(**names)
            self.files[asset] = archive(asset, self.software["binary"].format(**names))
            self.digests[asset] = "sha256:" + hashlib.sha256(self.files[asset]).hexdigest()
            if self.software["checksums"]:
                line = f"{self.digests[asset][7:]}  {asset}\n"
                sums.setdefault(self.software["checksums"].format(**names), []).append(line)
        self.files.update({name: "".join(lines).encode() for name, lines in sums.items()})

    def __call__(self, url):
        self.fetched.append(url)
        repository = self.software["repository"]
        if url == f"https://api.github.com/repos/{repository}/releases?per_page=100":
            return json.dumps(self.releases).encode()
        if url.startswith(f"https://api.github.com/repos/{repository}/releases/tags/v"):
            assets = [{"name": name, "digest": self.digests.get(name)} for name in self.files]
            return json.dumps({"assets": assets}).encode()
        match = re.fullmatch(rf"https://github\.com/{repository}/releases/download/v[\d.]+/(.+)", url)
        if not match or match[1] not in self.files:
            raise urllib.error.HTTPError(url, 404, "Not Found", None, None)
        return self.files[match[1]]


class HostSoftwareUpdateTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for path in (updater.INSTALLER, updater.CATALOG, updater.COMPOSE, updater.HELM):
            (self.root / path).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / path, self.root / path)
        self.before = self.contents()

    def contents(self):
        return [(self.root / path).read_text() for path in (updater.INSTALLER, updater.CATALOG)]

    def pin(self, identifier):
        variable = updater.SOFTWARE[identifier]["variable"]
        return re.search(rf'^{variable}="(.+)"$', self.contents()[0], re.MULTILINE)[1]

    def changed_lines(self):
        """The lines that are new in install.sh and in the catalog."""
        return [
            [line.strip() for line in after.splitlines() if line not in before.splitlines()]
            for before, after in zip(self.before, self.contents())
        ]

    def move_server(self, version, paths=(updater.COMPOSE, updater.HELM)):
        for path in paths:
            file = self.root / path
            file.write_text(file.read_text().replace(self.pin("spire-agent"), version))

    def test_new_version_changes_both_pins_and_nothing_else(self):
        for identifier, tag, version in (("alloy", "v99.1.0", "v99.1.0"), ("coredns", "v99.2.0", "99.2.0")):
            with self.subTest(identifier):
                self.before = self.contents()
                previous = self.pin(identifier)
                github = GitHub(identifier, [tag])
                github.publish(version)
                self.assertEqual(updater.update(identifier, self.root, github), (previous, version))
                variable = updater.SOFTWARE[identifier]["variable"]
                self.assertEqual(self.changed_lines(), [[f'{variable}="{version}"'], [f'let selected = "{version}"']])
                self.assertIsNone(updater.update(identifier, self.root, github))

    def test_spiffe_helper_takes_its_checksums_along(self):
        github = GitHub("spiffe-helper", ["v99.0.1"])
        github.publish("v99.0.1")
        updater.update("spiffe-helper", self.root, github)
        x86, arm = (
            github.digests[f"spiffe-helper_v99.0.1_Linux-{uname}.tar.gz"][7:] for uname in ("x86_64", "arm64"))
        installer, catalog = self.changed_lines()
        self.assertEqual(
            [" ".join(line.split()) for line in installer],
            [
                'SPIFFE_HELPER_VERSION="v99.0.1"',
                f"v99.0.1/x86_64) expected={x86} ;;",
                f"v99.0.1/arm64) expected={arm} ;;",
            ],
        )
        self.assertEqual(catalog, ['let selected = "v99.0.1"', f'? "{x86}"', f': "{arm}"'])

    def test_picks_the_highest_stable_version(self):
        github = GitHub("coredns", ["v99.9.0", "v99.10.0", "v99.2.7", "v99.11.0-rc.1", "v011"])
        github.releases.append({"tag_name": "v99.12.0", "draft": False, "prerelease": True})
        github.releases.append({"tag_name": "v99.13.0", "draft": True, "prerelease": False})
        github.publish("99.10.0")
        self.assertEqual(updater.update("coredns", self.root, github)[1], "99.10.0")

    def test_never_goes_back(self):
        self.assertIsNone(updater.update("coredns", self.root, GitHub("coredns", ["v0.1.0"])))
        self.assertEqual(self.contents(), self.before)

    def test_spire_waits_for_the_server(self):
        previous = self.pin("spire-agent")
        github = GitHub("spire-agent", ["v99.0.0"])
        github.publish("99.0.0")
        self.assertIsNone(updater.update("spire-agent", self.root, github))
        self.move_server("99.0.0", [updater.COMPOSE])
        self.assertIsNone(updater.update("spire-agent", self.root, github), "Helm's server is still older")
        self.move_server("99.0.0", [updater.HELM])
        self.assertEqual(updater.update("spire-agent", self.root, github), (previous, "99.0.0"))

    def test_a_release_that_cannot_be_installed_changes_nothing(self):
        asset = "coredns_99.0.0_linux_arm64.tgz"

        def no_asset(github):
            del github.files[asset]

        def other_content(github):
            github.files[asset] = archive(asset, "other")

        def not_as_published(github):
            other_content(github)
            github.digests[asset] = None

        def not_listed(github):
            github.files[asset + ".sha256"] = b""

        def no_program(github):
            not_as_published(github)
            digest = hashlib.sha256(github.files[asset]).hexdigest()
            github.files[asset + ".sha256"] = f"{digest}  {asset}\n".encode()

        for damage, message in (
            (no_asset, "has no"),
            (other_content, "isn't the file that GitHub recorded"),
            (not_as_published, "published checksum"),
            (not_listed, "published checksum"),
            (no_program, "doesn't contain coredns"),
        ):
            with self.subTest(damage.__name__):
                github = GitHub("coredns", ["v99.0.0"])
                github.publish("99.0.0")
                damage(github)
                with self.assertRaisesRegex(updater.UpdateError, message):
                    updater.update("coredns", self.root, github)
                self.assertEqual(self.contents(), self.before)

    def test_refuses_pins_that_differ(self):
        catalog = self.root / updater.CATALOG
        catalog.write_text(catalog.read_text().replace(f'"{self.pin("coredns")}"', '"0.0.1"'))
        with self.assertRaisesRegex(updater.UpdateError, "different versions"):
            updater.update("coredns", self.root, GitHub("coredns", ["v99.0.0"]))

    def test_description_links_the_release(self):
        for identifier, software in updater.SOFTWARE.items():
            body = updater.pull_request_body(identifier, software["prefix"] + "1.0.0", software["prefix"] + "1.1.0")
            self.assertIn(f"{software['repository']}/releases/tag/v1.1.0)", body)
            self.assertIn(f"{software['repository']}/compare/v1.0.0...v1.1.0)", body)


if __name__ == "__main__":
    unittest.main()
