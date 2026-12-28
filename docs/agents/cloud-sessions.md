# Claude cloud sessions

Notes for agents working on this repository in a Claude cloud session or project
thread (Ubuntu 24.04, 4 vCPU, 16 GB RAM). A project thread does not run this
repository's `.claude/settings.json` hooks or apply its `env`, so its tools come
from the cloud environment's setup script. The log is `/var/log/strato-setup.log`.

## What is installed

Swift at CI's version, the development packages the builds link, PostgreSQL 16
with the test role and database, cvc5, `qemu-img`, `ovsdb-server`, ShellCheck,
the web UI's Playwright Chromium, and buf with `protoc-gen-swift`. If `swift` is
missing, run `CLAUDE_CODE_REMOTE=true .claude/hooks/startup.sh`.

## Before the first Swift build

A cold `swift build --build-tests` takes about 6 minutes for the agent and
10 or more for the control plane. Start from main's build instead:

```bash
scripts/ci/swift-build-cache.sh restore                # both packages
scripts/ci/swift-build-cache.sh restore control-plane  # one
```

It needs the checkout at `/home/user/strato`, and it skips a package that already
has a `.build` folder, so run it before `swift package resolve`. Files that
differ from main are recompiled, so it is safe on any branch. The Swift Build
Cache workflow republishes it daily. If it refuses or fails, build normally.

## Services

Only files survive from setup, so start what you need:

```bash
service postgresql start                          # control-plane tests
source /opt/strato-protocol-tools/env.sh          # scripts/protocol/check-agent-protocol.sh
(dockerd >/tmp/dockerd.log 2>&1 &)                # compose stack, Dagger
```

Set `STRATO_TEST_DISPOSABLE_POSTGRES=1` for faster control-plane tests and
`LOG_LEVEL=error` to keep SQL logging out of the output.

## What cannot run here

- There is no `/dev/kvm`, so no real VMs. Use [`strato-dev`](strato-dev.md).
- The kernel has no IPv6. The agent's `MetadataHTTPServerTests` IPv6 case and the
  control plane's `GuardedHTTPClientTests` "dead first address falls over" fail
  for that reason alone.
