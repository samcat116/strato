# Key Service

The key service holds the keys that sign the certificates of VMs and sandboxes,
one for each organization. It is an [OpenBao](https://openbao.org) server that
Strato installs next to the control plane. For the certificates themselves, see
[Guest Identity](./guest-identity.md).

It runs by itself once installed. What it needs from you is a backup.

::: danger Back up the unseal key
The unseal key encrypts everything in the key service, its backups included.
Without it, both are unreadable for good. Copy it somewhere outside this
deployment today.
:::

## Install

### Docker Compose

A new install needs nothing extra: `./setup.sh` generates the secrets, and
`docker compose up -d` starts the `key-service` container.

If `.env` has no key service secrets, run `./setup.sh` again before the next
`docker compose up -d`. It adds the three secrets and changes nothing else.

| In `.env` | What it is |
| --- | --- |
| `KEY_SERVICE_UNSEAL_KEY` | Encrypts the volume and its backups. Never change it |
| `KEY_SERVICE_SECRET` | What the control plane signs in with |
| `KEY_SERVICE_OPERATOR_PASSWORD` | Your password, for the user `operator` |

The server listens on loopback, inside the network namespace that it shares with
the control plane, so nothing outside can reach it.

### Kubernetes

The chart runs it as a StatefulSet with one pod and a 1 GiB volume. It generates
the secrets and a TLS certificate into the Secret `<release>-key-service`, reads
them back on every upgrade, and leaves the Secret in place on `helm uninstall`.
A network policy admits only the control plane.

| Value | Use |
| --- | --- |
| `keyService.existingSecret` | Supply the secrets yourself. **Required if you deploy with `helm template`, Argo CD or anything else that can't read the cluster**, because the chart would generate a new unseal key each time |
| `keyService.external.address` | Use an OpenBao or HashiCorp Vault that you already run |
| `keyService.seal`, `keyService.extraEnv` | Unseal with a cloud KMS in place of the key in the Secret |
| `keyService.enabled` | Set to `false` to run without one. Certificates can then not be turned on |

### Your own OpenBao or Vault

Set it up as in
[`strato.hcl`](https://github.com/samcat116/strato/blob/main/deploy/compose/key-service/strato.hcl):
a PKI engine at `guest-pki` with the role `guest`, and an AppRole `control-plane`
with the policy shown there. Then set:

| Variable | Value |
| --- | --- |
| `KEY_SERVICE_ADDRESS` | Its address. Must be `https`, except on loopback |
| `KEY_SERVICE_SECRET` | The AppRole's secret ID |
| `KEY_SERVICE_CA_CERT_PATH` | The CA that signed its certificate, if it isn't a public one |

## Sign in

The examples on this page use `bao`, which stands for:

::: code-group

```bash [Docker Compose]
# in deploy/compose
bao() { docker compose exec key-service bao "$@"; }
```

```bash [Kubernetes]
bao() { kubectl exec -it <release>-strato-control-plane-key-service-0 -- bao "$@"; }
```

:::

Sign in with the operator password. The session lasts an hour, and the token is
kept in the container until it restarts.

```bash
bao login -method=userpass username=operator
```

On Kubernetes, read the password with:

```bash
kubectl get secret <release>-strato-control-plane-key-service \
  -o jsonpath='{.data.operator-password}' | base64 -d
```

## Back up

A backup is a snapshot plus the unseal key.

```bash
bao operator raft snapshot save /tmp/keys.snap
```

::: code-group

```bash [Docker Compose]
docker compose cp key-service:/tmp/keys.snap ./keys.snap
```

```bash [Kubernetes]
kubectl cp <release>-strato-control-plane-key-service-0:/tmp/keys.snap ./keys.snap
```

:::

Take one after an organization turns on its first certificate, because that is
when its key is created. Nothing else that matters changes afterwards.

Keep the snapshot and the unseal key in different places. Together, they are
every organization's signing key.

## Restore

Restore onto an empty key service that has the **same unseal key** as the one the
snapshot came from.

1. Put the old `KEY_SERVICE_UNSEAL_KEY` in place, in `.env` or in the Secret, and
   start the key service on an empty volume.
2. Sign in as `operator`.
3. Copy the snapshot into the container's `/tmp`, and run
   `bao operator raft snapshot restore /tmp/keys.snap`.
4. The control plane's secret and the operator password are now the ones from the
   time of the snapshot. If they differ from `.env` or the Secret, put the old
   ones back there, or [change them](#change-a-secret) in the key service.

Then turn certificates off and on again for one guest, and check that it gets a
certificate.

## If the data is lost

Without a snapshot or without its unseal key, the authorities are gone, and with
them the trust that other services placed in them.

1. Start the key service on an empty volume.
2. In each organization, [bring its new key into
   use](./guest-identity.md#after-an-organization-gets-a-new-key). Until
   every guest has its new certificate, some of them refuse each other.

## Upgrade

With Docker Compose, [`./update.sh`](./docker-compose.md#updating) does this and
backs up first. Otherwise, change the image version and redeploy. The key service is away for a few seconds,
which guests don't notice. Take a snapshot first: an older OpenBao may not read
data that a newer one wrote.

## Change a secret

**The control plane's secret:** add the new one, then switch the control plane to
it, then remove the old one.

```bash
bao write auth/approle/role/control-plane/custom-secret-id secret_id=<new secret>
bao list auth/approle/role/control-plane/secret-id
bao write auth/approle/role/control-plane/secret-id-accessor/destroy \
  secret_id_accessor=<accessor of the old one>
```

`bao write auth/approle/role/control-plane/secret-id-accessor/lookup
secret_id_accessor=<accessor>` shows when each was created.

**The operator password:**

```bash
bao write auth/userpass/users/operator/password password=<new password>
```

**The unseal key** can't simply be replaced. See OpenBao's
[static seal](https://openbao.org/docs/configuration/seal/static/) for its
rotation, which needs both keys for one start.

## Change the rules

`strato.hcl` is applied once, when the key service starts on an empty volume. On
one that is already running, make the same change by hand:

```bash
bao read guest-pki/roles/guest
bao patch guest-pki/roles/guest max_ttl=12h
bao policy read control-plane
```

If a Strato release changes `strato.hcl`, its release notes say what to run.

## Remove an organization's authority

Deleting an organization stops its certificates, but leaves its key, because the
control plane may not delete one. To remove it as well:

```bash
bao list -detailed guest-pki/issuers      # names are org-<organization ID>
bao delete guest-pki/issuer/org-<organization ID>
bao delete guest-pki/key/org-<organization ID>
```

This can't be undone, except from a snapshot.

## When it is down

No certificates are signed or renewed, and turning them on answers `503`. Guests
keep the certificates they have until those expire, by default at least 24 more
minutes for a VM and 6 for a sandbox. Don't restart `strato-agent` meanwhile: it
holds them only in memory. Nothing else in Strato is affected.

`strato_guest_signer_requests_total` counts the requests to it by organization and
result, which tells a key service that is down from one organization whose signer is
broken: see
[Guest certificates are failing](./observability.md#guest-certificates-are-failing).
If it comes back without its data, the next time someone turns certificates on for an
organization it gets a new signer, and the audit trail an
`identity.guest_signer_replaced` event. The server writes every request to its log, with
secrets hashed.

| Symptom | Likely cause |
| --- | --- |
| It stays unhealthy, and the log says `failed to unseal core` | The unseal key isn't the one the volume was created with |
| The control plane logs `permission denied` or `invalid role or secret ID` | `KEY_SERVICE_SECRET` was changed after the first start. Set it back, or [change it](#change-a-secret) in the key service too |
| `docker compose up` says to run `./setup.sh` | `.env` has no key service secrets |
