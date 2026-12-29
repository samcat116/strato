#!/usr/bin/env python3
"""Move one pinned piece of host software to its newest release.

    deploy/agent/update-host-software.py coredns [--body FILE]

Changes the version, and the checksums where the installer carries them, in
install.sh and in the agent's HostSoftwareCatalog. Every download for both
architectures is fetched and checked first, so a release that install.sh could
not install changes nothing. Downloaded programs are never run.

SPIRE is the exception to "newest": its agent must not get ahead of the server,
so it follows the versions that Compose and Helm pin for the server.

Prints what it did. Under GitHub Actions it also sets the step outputs `version`
and `previous`, which stay unset when there is nothing to do.
"""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import sys
import tarfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[2]
INSTALLER = Path("deploy/agent/install.sh")
CATALOG = Path("agent/Sources/StratoAgentCore/HostSoftwareCatalog.swift")
COMPOSE = Path("deploy/compose/docker-compose.yml")
HELM = Path("deploy/helm/strato-control-plane/values.yaml")

# uname-style name, Go-style name
ARCHITECTURES = (("x86_64", "amd64"), ("arm64", "arm64"))

# `asset`, `checksums` and `binary` name what install.sh downloads and unpacks.
# {version} is the pin as install.sh writes it.
SOFTWARE = {
    "spire-agent": {
        "name": "the SPIRE agent",
        "repository": "spiffe/spire",
        "variable": "SPIRE_VERSION",
        "entry": "spireAgent",
        "prefix": "",
        "asset": "spire-{version}-linux-{go}-musl.tar.gz",
        "checksums": "spire-{version}-linux-{go}-musl_sha256sum.txt",
        "binary": "spire-{version}/bin/spire-agent",
        "check": "The SPIRE server already uses this version. Hosts move over with "
        "`install.sh --upgrade-spire-agent`, after their server.",
    },
    "alloy": {
        "name": "Grafana Alloy",
        "repository": "grafana/alloy",
        "variable": "ALLOY_VERSION",
        "entry": "alloy",
        "prefix": "v",
        "asset": "alloy-linux-{go}.zip",
        "checksums": "SHA256SUMS",
        "binary": "alloy-linux-{go}",
        "check": "Run the new version with the `config.alloy` that `write_telemetry_config` in "
        "`install.sh` writes, and look for components that aren't healthy.",
    },
    "spiffe-helper": {
        "name": "spiffe-helper",
        "repository": "spiffe/spiffe-helper",
        "variable": "SPIFFE_HELPER_VERSION",
        "entry": "spiffeHelper",
        "prefix": "v",
        "asset": "spiffe-helper_{version}_Linux-{uname}.tar.gz",
        # None is published, so install.sh and the catalog carry the digests.
        "checksums": None,
        "binary": "spiffe-helper",
        "check": "Run the new version with the `helper.conf` that `write_telemetry_config` in "
        "`install.sh` writes, and see that it writes and renews the certificate files.",
    },
    "coredns": {
        "name": "CoreDNS",
        "repository": "coredns/coredns",
        "variable": "COREDNS_VERSION",
        "entry": "coredns",
        "prefix": "",
        "asset": "coredns_{version}_linux_{go}.tgz",
        "checksums": "coredns_{version}_linux_{go}.tgz.sha256",
        "binary": "coredns",
        "check": "The agent relies on how CoreDNS reloads zones. In a container of its own, with `dig` "
        "installed and the new `coredns` downloaded, run:\n\n"
        "  ```\n"
        "  STRATO_TEST_COREDNS_BINARY=/path/to/coredns \\\n"
        "    swift test --package-path agent --filter ResolverUpdateLifecycleTests\n"
        "  ```",
    },
}


class UpdateError(Exception):
    pass


def fetch(url):
    request = urllib.request.Request(url, headers={"User-Agent": "host-software-update"})
    token = os.environ.get("GH_TOKEN")
    if token and url.startswith("https://api.github.com/"):
        request.add_header("Authorization", f"Bearer {token}")
    with urllib.request.urlopen(request, timeout=120) as response:
        return response.read()


def number(version):
    """1.16.1 or v1.16.1 as a tuple, or None for anything else, such as an rc."""
    match = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", version)
    return tuple(map(int, match.groups())) if match else None


def replace_once(text, pattern, replacement, what):
    """Replaces group 1 of the only match of `pattern`."""
    matches = list(re.finditer(pattern, text, re.MULTILINE))
    if len(matches) != 1:
        raise UpdateError(f"expected {what} once, found it {len(matches)} times")
    start, end = matches[0].span(1)
    return text[:start] + replacement + text[end:]


def find_once(text, pattern, what):
    matches = re.findall(pattern, text, re.MULTILINE)
    if len(matches) != 1:
        raise UpdateError(f"expected {what} once, found it {len(matches)} times")
    return matches[0]


def server_version(root):
    """The SPIRE server's version. While Compose and Helm differ, the older one."""
    compose = set(re.findall(r"\$\{SPIRE_VERSION:-([^}]+)\}", (root / COMPOSE).read_text()))
    helm = find_once(
        (root / HELM).read_text(),
        r"^ +repository: ghcr\.io/spiffe/spire-server\n(?: +#.*\n)* +tag: \"([^\"]+)\"",
        "the SPIRE server's tag in the Helm values",
    )
    versions = compose | {helm}
    if not compose or any(number(version) is None for version in versions):
        raise UpdateError(f"can't read the SPIRE server's version: {sorted(versions)}")
    return min(versions, key=number)


def newest_release(repository, fetch):
    """The highest stable version. GitHub's own "latest" can be a fix for an older series."""
    releases = json.loads(fetch(f"https://api.github.com/repos/{repository}/releases?per_page=100"))
    tags = [r["tag_name"] for r in releases if not r["draft"] and not r["prerelease"] and number(r["tag_name"])]
    if not tags:
        raise UpdateError(f"{repository} has no stable release")
    return max(tags, key=number)


def members(asset, content):
    if asset.endswith(".zip"):
        with zipfile.ZipFile(io.BytesIO(content)) as archive:
            return archive.namelist()
    with tarfile.open(fileobj=io.BytesIO(content), mode="r:gz") as archive:
        return [member.name for member in archive]


def verified_digests(software, version, fetch):
    """Downloads the asset for each architecture, checks it and returns {uname: sha256}."""
    tag = "v" + version.removeprefix("v")
    base = f"https://github.com/{software['repository']}/releases/download/{tag}"
    # What GitHub itself recorded at upload. Older releases have none.
    release = json.loads(fetch(f"https://api.github.com/repos/{software['repository']}/releases/tags/{tag}"))
    recorded = {asset["name"]: asset.get("digest") for asset in release["assets"]}
    digests = {}
    for uname, go in ARCHITECTURES:
        names = {"version": version, "go": go, "uname": uname}
        asset = software["asset"].format(**names)
        if asset not in recorded:
            raise UpdateError(f"{software['name']} {version} has no {asset}")
        content = fetch(f"{base}/{asset}")
        digest = hashlib.sha256(content).hexdigest()
        if recorded[asset] and recorded[asset] != f"sha256:{digest}":
            raise UpdateError(f"{asset} isn't the file that GitHub recorded")
        if software["checksums"]:
            listed = fetch(f"{base}/{software['checksums'].format(**names)}").decode()
            lines = [line.split() for line in listed.splitlines()]
            if [digest] != [line[0].lower() for line in lines if len(line) == 2 and line[1].lstrip("*") == asset]:
                raise UpdateError(f"{asset} doesn't match its published checksum")
        binary = software["binary"].format(**names)
        if binary not in members(asset, content):
            raise UpdateError(f"{asset} doesn't contain {binary}")
        digests[uname] = digest
    return digests


def update(identifier, root=ROOT, fetch=fetch):
    """Returns (previous, new) after changing the files, or None if the pin is current."""
    software = SOFTWARE[identifier]
    installer = (root / INSTALLER).read_text()
    catalog = (root / CATALOG).read_text()
    pin = rf'^{software["variable"]}="([^"]+)"$'
    entry = rf'^    static let {software["entry"]}: Entry = \{{\n        let selected = "([^"]+)"$'
    current = find_once(installer, pin, software["variable"])
    if find_once(catalog, entry, f"the catalog's {identifier}") != current:
        raise UpdateError(f"install.sh and the catalog pin different versions of {identifier}")

    if identifier == "spire-agent":
        target = server_version(root)
    else:
        target = newest_release(software["repository"], fetch)
    target = software["prefix"] + target.removeprefix("v")
    if number(current) is None:
        raise UpdateError(f"can't compare the pinned version {current}")
    if number(target) <= number(current):
        return None

    digests = verified_digests(software, target, fetch)
    installer = replace_once(installer, pin, target, software["variable"])
    catalog = replace_once(catalog, entry, target, f"the catalog's {identifier}")
    if software["checksums"] is None:
        for uname, digest in digests.items():
            case = rf"^    {re.escape(current)}/{uname}\) +expected=([0-9a-f]{{64}}) ;;$"
            old = find_once(installer, case, f"the {uname} checksum")
            installer = replace_once(installer, case, digest, f"the {uname} checksum")
            installer = replace_once(
                installer, rf"^    ({re.escape(current)})/{uname}\)", target, f"the {uname} checksum's version")
            catalog = replace_once(catalog, f'"({old})"', digest, f"the catalog's {uname} checksum")

    (root / INSTALLER).write_text(installer)
    (root / CATALOG).write_text(catalog)
    return current, target


def pull_request_body(identifier, previous, version):
    software = SOFTWARE[identifier]
    tags = ["v" + v.removeprefix("v") for v in (previous, version)]
    url = f"https://github.com/{software['repository']}"
    return f"""Moves {software['name']} on hypervisor hosts from {previous} to {version}, in `install.sh` and in the agent's
host software catalog. The downloads for both architectures were fetched and their checksums verified.

[Release notes]({url}/releases/tag/{tags[1]}) · [All changes]({url}/compare/{tags[0]}...{tags[1]})

Before merging:

- Read the release notes of every version in between.
- {software['check']}
- Run `swift test --package-path agent --filter HostSoftwareCatalogTests`. CI doesn't run it.

Closing this pull request declines this version. The next one gets a pull request of its own.

Opened by `.github/workflows/host-software-updates.yaml`.
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("software", choices=SOFTWARE)
    parser.add_argument("--body", type=Path, help="write the pull request's description here")
    arguments = parser.parse_args()
    try:
        changed = update(arguments.software)
    except (UpdateError, OSError) as error:
        sys.exit(f"error: {arguments.software}: {error}")
    if changed is None:
        print(f"{arguments.software} is up to date")
        return
    previous, version = changed
    print(f"{arguments.software}: {previous} -> {version}")
    if arguments.body:
        arguments.body.write_text(pull_request_body(arguments.software, previous, version))
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            output.write(f"previous={previous}\nversion={version}\n")


if __name__ == "__main__":
    main()
