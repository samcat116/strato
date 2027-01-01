# Strato's package source for hosts

Hosts get Open vSwitch, OVN and FRR from Ubuntu. Where Ubuntu doesn't have a
version that Strato needs, it comes from here: a small apt repository in a
[GitHub release](https://github.com/samcat116/strato/releases/tag/host-packages-1).

| Set | Packages | Why |
| --- | --- | --- |
| `host-packages-1` | OVN 26.03.3, as in Ubuntu's `resolute-proposed` | Removing a security group rule left open connections half working ([#1657](https://github.com/samcat116/strato/issues/1657)) |

## How it works

- **A set never changes.** A new version means a new set with the next number, and
  hosts get its address with the next Strato release. So each release names the
  versions that it was tested with.
- **The key signs one set and is then deleted.** `strato.sources` has its public
  half, and hosts accept nothing that another key signed. There is no secret to
  guard, and nobody can sign another set for hosts that have this one.
- **apt takes only the packages that `strato.pref` names** from here. They have the
  same priority as Ubuntu's, so the newest version wins, wherever it is.
- `strato-agent host setup` and `install.sh` add the source on hosts with Ubuntu
  26.04 whose packages Strato looks after, and
  [`deploy/ovn-central`](../ovn-central/) uses it for its image. An operator starts
  each update of OVN: see "Updating host packages" in
  [the agent guide](../../docs/deployment/agents.md).

## Making a new set

1. Change `packages.txt`. Take the checksums from Ubuntu's signed package lists, and
   not from the files that you download. Keep the packages of the set before, so
   that hosts can go back to them. Packages need a version for amd64 and one for
   arm64.
2. On Ubuntu, with `apt-utils`, `gpg` and `gpgv`, run `./host-packages.sh new 2` with the next
   number. It signs the set, and writes `Packages`, `InRelease` and `strato.sources`.
3. Copy `strato.sources`, and `strato.pref` if it changed, to
   `HostPackageSource.swift` and `install.sh`, and set the versions in
   `HostPackageSource.swift`. `HostSetupFilesTests` compares them all.
4. Add the set to the table above and to `release-notes.md`, and try the update on a
   test host.

On `main`, `host-packages.yaml` downloads the packages again, checks them against the
signed list, and publishes the release. Don't delete the release of a set that
hosts still use: `apt-get update` would fail on them.

A package that Ubuntu doesn't have at all needs a build of our own first. Give it a
version that sorts before Ubuntu's, such as `26.03.4-0strato1~26.04.1`, so that
Ubuntu's replaces it later.
