#!/usr/bin/env bash
#
# First-run setup for the Strato single-host deployment.
# Generates a .env file with strong random secrets. Idempotent: if .env
# already exists nothing in it is changed (regenerating the database password
# would strand the already-initialized PostgreSQL volume). Secrets that a newer
# version needs are added at its end.
#
# Usage:
#   ./setup.sh                            # localhost, port 80
#   ./setup.sh --hostname strato.example.com
#   ./setup.sh --hostname localhost --port 8888
set -euo pipefail

cd "$(dirname "$0")"

HOSTNAME_ARG="localhost"
PORT_ARG="80"
# Envoy mTLS listener agents connect to. setup.sh records the SPIRE node port
# separately below so the advertised node-attestation address stays aligned.
AGENT_MTLS_PORT="8443"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --hostname)
      HOSTNAME_ARG="$2"
      shift 2
      ;;
    --port)
      PORT_ARG="$2"
      shift 2
      ;;
    -h|--help)
      sed -n '3,12p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown argument: $1 (see --help)" >&2
      exit 1
      ;;
  esac
done

key_service_secrets() {
  cat <<EOF
# --- Key service (signs VM and sandbox certificates) ---
# Encrypts the key service's volume. If it is lost, so is every organization's
# signing key: back it up together with the volume, but not in the same place.
KEY_SERVICE_UNSEAL_KEY=$(openssl rand -hex 32)
# How the control plane signs in to it, and how an operator does. Both are read
# only when it first starts, so changing them here later has no effect.
KEY_SERVICE_SECRET=$(openssl rand -hex 32)
KEY_SERVICE_OPERATOR_PASSWORD=$(openssl rand -hex 32)
EOF
}

if [[ -f .env ]]; then
  echo ".env already exists — leaving its settings untouched."
  # The one thing it adds: a .env from before the key service existed has none
  # of its secrets, and the stack refuses to start without them.
  if ! grep -q '^KEY_SERVICE_UNSEAL_KEY=' .env; then
    command -v openssl >/dev/null 2>&1 || { echo "Error: openssl is required to generate secrets." >&2; exit 1; }
    { echo; key_service_secrets; } >> .env
    echo "Added the key service's secrets to .env. Back up the new KEY_SERVICE_UNSEAL_KEY."
  fi
  echo "To reconfigure non-secret settings, edit .env directly."
  # Upgrade guard: agents now authenticate over Envoy mTLS on :${AGENT_MTLS_PORT},
  # so EXTERNAL_HOSTNAME must carry that port. A .env generated before this
  # (EXTERNAL_HOSTNAME = the browser endpoint) makes the control plane emit
  # agent bootstrap URLs that dial the wrong port.
  if grep -q '^EXTERNAL_HOSTNAME=' .env && ! grep -qE "^EXTERNAL_HOSTNAME=.+:${AGENT_MTLS_PORT}\$" .env; then
    echo
    echo "WARNING: EXTERNAL_HOSTNAME in .env is not '<hostname>:${AGENT_MTLS_PORT}'."
    echo "Agents authenticate over Envoy mTLS now — set it to your hostname with"
    echo ":${AGENT_MTLS_PORT} appended, or agent bootstrap commands will dial the wrong port."
  fi
  # An existing .env generated with HTTP_PORT == the mTLS port can't stand up:
  # nginx and Envoy would both try to publish that host port.
  if grep -qE "^HTTP_PORT=${AGENT_MTLS_PORT}\$" .env; then
    echo
    echo "WARNING: HTTP_PORT in .env is ${AGENT_MTLS_PORT}, which collides with the"
    echo "agent mTLS port. Change HTTP_PORT — nginx and Envoy cannot share it."
  fi
  exit 0
fi

if ! command -v openssl >/dev/null 2>&1; then
  echo "Error: openssl is required to generate secrets." >&2
  exit 1
fi

# The Envoy agent-mTLS listener claims ${AGENT_MTLS_PORT}; the browser proxy
# cannot also bind it. Reject the collision rather than generate an unstartable
# stack (both services would try to publish the same host port).
if [[ "$PORT_ARG" == "$AGENT_MTLS_PORT" ]]; then
  echo "Error: --port $PORT_ARG collides with the agent mTLS port (${AGENT_MTLS_PORT})." >&2
  echo "Pick a different HTTP port (the mTLS listener needs ${AGENT_MTLS_PORT})." >&2
  exit 1
fi

# WebAuthn requires a secure context: plain HTTP is only allowed for
# localhost. Any real hostname must be served over HTTPS (terminate TLS in
# front of the proxy service, or extend nginx.conf with a TLS listener).
if [[ "$HOSTNAME_ARG" == "localhost" || "$HOSTNAME_ARG" == "127.0.0.1" ]]; then
  SCHEME="http"
else
  SCHEME="https"
fi

if [[ ( "$SCHEME" == "http" && "$PORT_ARG" != "80" ) || ( "$SCHEME" == "https" && "$PORT_ARG" != "443" ) ]]; then
  ORIGIN="${SCHEME}://${HOSTNAME_ARG}:${PORT_ARG}"
else
  ORIGIN="${SCHEME}://${HOSTNAME_ARG}"
fi

# Agents authenticate over mTLS to the Envoy listener, a TLS port separate from
# the browser proxy, so EXTERNAL_HOSTNAME points at <hostname>:<mTLS port>
# regardless of the HTTP port. The control plane always emits wss:// agent URLs
# when SPIRE is enabled, so this works for http:// (localhost) origins too.
EXTERNAL_HOSTNAME="${HOSTNAME_ARG}:${AGENT_MTLS_PORT}"

# Browsers send every name under localhost to this machine. Any other host name
# needs a wildcard DNS record and certificate, or an address of its own.
SANDBOX_PREVIEW_ORIGIN=""
if [[ "$HOSTNAME_ARG" == "localhost" ]]; then
  SANDBOX_PREVIEW_ORIGIN="${SCHEME}://*.${ORIGIN#*://}"
fi
SPIRE_NODE_PORT="${SPIRE_NODE_PORT:-8085}"

umask 077
cat > .env <<EOF
# Generated by setup.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ). Mode 0600 — this
# file holds the deployment's secrets. Do not commit it.

# --- Secrets (generated; keep database/Valkey passwords stable after first
# --- start, and rotate the encryption key only with the procedure below) ---
POSTGRES_PASSWORD=$(openssl rand -hex 32)
VALKEY_PASSWORD=$(openssl rand -hex 32)
# Encrypts recoverable stored secrets at rest in the database. If this key is
# lost, those secrets become unreadable. Rotate it with the previous-key
# procedure in docs/deployment/docker-compose.md; never replace it by itself.
STRATO_SECRET_ENCRYPTION_KEY=$(openssl rand -hex 32)
# Comma-separated decrypt-only keys. Empty until a rotation is in progress.
STRATO_SECRET_ENCRYPTION_KEYS_PREVIOUS=
# Lets the outside DNS exporter read the zones it serves. Only used with
# COMPOSE_PROFILES=dns; see docs/deployment/docker-compose.md.
DNS_EXPORT_TOKEN=$(openssl rand -hex 32)

$(key_service_secrets)

# --- Hostname / WebAuthn ---
# The exact origin users visit in the browser. Passkey registration fails if
# this does not match, so change it (and re-register users) when the
# hostname changes. Non-localhost hostnames require HTTPS.
STRATO_HOSTNAME=${HOSTNAME_ARG}
# Host:port agents use to reach the control plane over mTLS (the Envoy
# listener); embedded in the bootstrap commands the UI generates. This is the
# agent-facing endpoint, not the browser proxy.
EXTERNAL_HOSTNAME=${EXTERNAL_HOSTNAME}
# Public SPIRE node API agents use for node attestation. Keep this address in
# lockstep with the published SPIRE_NODE_PORT when overriding its default.
SPIRE_NODE_PORT=${SPIRE_NODE_PORT}
SPIRE_SERVER_PUBLIC_ADDRESS=${HOSTNAME_ARG}:${SPIRE_NODE_PORT}
# Published proxy origin (the browser URL). Only used as the BASE_URL default
# below; agents fetch images through the mTLS listener, not this origin.
CONTROL_PLANE_URL=${ORIGIN}
# Public origin used to build OIDC redirect URIs (SSO login callback and
# post-logout redirect). Must be the exact browser origin; OIDC login fails
# loudly in production when this is unset.
BASE_URL=${ORIGIN}
WEBAUTHN_RELYING_PARTY_ID=${HOSTNAME_ARG}
WEBAUTHN_RELYING_PARTY_NAME=Strato
WEBAUTHN_RELYING_PARTY_ORIGIN=${ORIGIN}
# Whether visitors may create their own accounts from the sign-in screen. Set
# to false once your users are provisioned (admin invites or SSO) — the "Create
# one" link disappears and /api/users/register is refused. The first account is
# always creatable, so this is safe to turn off before the initial setup.
SELF_REGISTRATION_ENABLED=true
# To grant bare membership on first self-enrollment, uncomment and replace
# the placeholder with an existing organization's UUID.
# DEFAULT_ORGANIZATION_ID=<organization-uuid>
# Where browsers see what listens on ports inside sandboxes, such as
# https://*.previews.example.com. Empty turns that off. Use a domain that
# Strato itself is not under; see docs/deployment/sandbox-previews.md.
SANDBOX_PREVIEW_ORIGIN=${SANDBOX_PREVIEW_ORIGIN}

# --- Service settings ---
HTTP_PORT=${PORT_ARG}
# Set to true once TLS is terminated in front of the proxy (required for any
# non-localhost origin). Makes the session cookie Secure and enables HSTS; leave
# false for plaintext http:// or the browser will drop the session cookie.
HTTP_TLS_ENABLED=$([[ "$SCHEME" == "https" ]] && echo true || echo false)
# Trusted proxy hops for reading the client IP in rate limiting. An HTTPS origin
# terminates TLS in front of nginx (terminator + nginx = 2 hops); plain http
# reaches nginx directly (1 hop). Setting this too low would bucket every client
# behind the outer proxy, so one user's failed logins could lock out the rest.
RATE_LIMIT_TRUSTED_PROXY_HOPS=$([[ "$SCHEME" == "https" ]] && echo 2 || echo 1)
LOG_LEVEL=info
# Image tag to deploy. \`main\` is rebuilt on every main-branch merge; pin an
# immutable build (e.g. STRATO_VERSION=main-abc123def456) or, once versioned
# releases exist, a release tag for reproducible deployments.
STRATO_VERSION=main
EOF

echo "Wrote .env (mode 0600) for ${ORIGIN}"
if [[ "$SCHEME" == "https" ]]; then
  echo
  echo "NOTE: ${HOSTNAME_ARG} is not localhost, so WebAuthn requires HTTPS."
  echo "Terminate TLS for ${ORIGIN} in front of the proxy service before"
  echo "registering users."
fi
echo
echo "Agents authenticate over mTLS: make sure ${HOSTNAME_ARG}:${AGENT_MTLS_PORT}"
echo "(Envoy) and ${HOSTNAME_ARG}:${SPIRE_NODE_PORT} (SPIRE) are reachable from your"
echo "hypervisor nodes. mTLS is end-to-end, so do NOT terminate TLS in front"
echo "of :${AGENT_MTLS_PORT}."
echo
echo "Next: docker compose up -d"
