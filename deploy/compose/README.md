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

For a scripted fresh deployment, `docker compose run --rm bootstrap` creates
a headless administrator, an organization, a project, and an API key; the guide
covers seeding an administrator for a person. To update an existing stack, use
`./redeploy.sh`.

Run `./smoke-test.sh --api-key sk_...` after deployment to verify the assembled
proxy, API, image download, and agent-mTLS paths.

To build from a working tree, create an untracked
`docker-compose.override.yml`; do not edit the tracked Compose file.
