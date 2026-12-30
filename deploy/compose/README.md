# Strato single-host deployment

Docker Compose is the supported way to run Strato on one machine without
Kubernetes. Installation, configuration, TLS, secrets, upgrades, and recovery
are documented in the
[Docker Compose deployment guide](../../docs/deployment/docker-compose.md).

## Quick start

```bash
./setup.sh
docker compose up -d
open http://localhost
```

Use `./setup.sh --hostname strato.example.com` for a real hostname. The setup
script creates `.env` once with strong random credentials and never overwrites
it.

To set up a fresh deployment from a terminal, run
`docker compose run --rm bootstrap bootstrap --admin-email you@example.com --env production`.
It makes you the administrator and prints a link for registering your passkey.

`./update.sh` updates the stack to the newest version. It checks the agents and
backs up first, and says how to go back if something fails.

Run `strato login`, then `./smoke-test.sh` after deployment to verify the assembled
proxy, API, image download, and agent-mTLS paths.

To build from a working tree, create an untracked
`docker-compose.override.yml`; do not edit the tracked Compose file.
