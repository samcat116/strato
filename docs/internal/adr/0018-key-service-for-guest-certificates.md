# ADR 0018: A key service signs guest certificates

- **Status**: Accepted
- **Date**: 2026-12-24
- **Deciders**: Sam Schmitt
- **Scope**: Where the keys that sign the X.509 certificates of VMs and
  sandboxes live, who may use them, and what each install has to run for that
- **Affects**: STR-22, STR-24, STR-167 and STR-168

## Summary

Every organization gets its own certificate authority, whose key is created
inside a separate key service and never leaves it. The key service is OpenBao,
which ships with the Compose stack and the Helm chart. The control plane decides
who gets a certificate and asks the key service to sign it.

## Context

Strato gives each VM and sandbox a SPIFFE identity, so that a customer's
workloads can prove who they are to each other. Something has to sign those
certificates, and whoever holds that key can impersonate every workload it
covers. The choice decides how much is lost in two cases:

- **The control plane is broken into**, or a backup of its database leaks.
- **One organization's trust should end**, without touching another's.

SPIRE already signs the certificates of agents and the control plane. A SPIRE
server signs for one trust domain with one key, so using it for guests would put
every customer under the key that also vouches for Strato's own parts, or need a
SPIRE server for each organization.

## Decision

1. **Each organization has its own trust domain and authority.** The domain is
   `org-<16 hex digits>.<platform trust domain>`, and is fixed when the
   organization first turns a certificate on. The names in it are
   `spiffe://<org domain>/vm/<id>` and `spiffe://<org domain>/sandbox/<id>`.
2. **The keys live in OpenBao**, in its PKI engine. OpenBao creates each key
   itself and has no call that returns it, not even for its operator.
3. **OpenBao enforces its own limits.** Whatever the control plane asks for, a
   certificate names one workload in an organization's domain, lasts at most a
   day, and is not a certificate authority. It can never name the control plane
   or an agent, because those are in the platform's domain.
4. **The control plane may create an authority, read its certificate, and have a
   guest's certificate signed.** It may not delete an authority, change the
   limits, or read a key.
5. **The control plane decides who gets a certificate**, on every request: the
   guest is registered, certificates are on for it, it should be running, and
   the agent that asks is the one it is placed on now.
6. **Every install runs the key service.** It holds one server and one volume.
   Installs that already run OpenBao or HashiCorp Vault can point the chart at
   theirs.
7. **OpenBao unseals itself with a key from the install's own secrets.** Nobody
   has to type anything after a restart. Installs with a cloud KMS or a hardware
   module can use that in its place.

## Consequences

- An attacker who controls the control plane can have certificates signed while
  they are in, for guests of any organization. They can't take a key away, so it
  ends when they are out, and at the latest a day after.
- A leaked database backup contains no key.
- On a single Compose host, the key service, its unseal key and the control
  plane are on the same machine. The protection there is against a break-in into
  the control plane's container and against leaked backups, not against someone
  who has root on the host.
- **There is one more thing to back up**, and its backup is worthless without the
  unseal key. [Key service](../../deployment/key-service.md) has the steps.
- While the key service is down, no certificate is signed. Guests keep the ones
  they have until they expire. Agents renew at half of the lifetime, which leaves
  about 30 minutes for a VM and 7 for a sandbox by default. Nothing else in Strato
  depends on it.
- If the key service's data is lost, every organization needs a new authority,
  and every service that trusts the old one has to learn the new one.
- Deleting an organization leaves its authority in the key service, because the
  control plane may not delete one. An operator can.
- **A guest's private key is made by its agent**, not by the key service, and
  only the agent and the guest ever hold it.
- Replacing an organization's authority on a schedule isn't built (STR-22). They
  last ten years.
- Two organizations' workloads don't trust each other. Exchanging bundles between
  organizations isn't built either.

## Alternatives considered

- **Keys in Strato's database, encrypted with the control plane's own key.** It
  needs nothing new to run, but a break-in into the control plane gives away
  every organization's key for good.
- **SPIRE's key.** Also nothing new to run, but all organizations share one
  authority with Strato's own parts, and nothing ties a guest to the agent that
  hosts it: SPIRE hands a guest entry only to the node it is parented to, and
  live migration and mixed-tenancy hosts would have to re-parent it at the right
  moment.
- **A SPIRE server for each organization.** Separate authorities, at the cost of
  a server per organization and an agent per organization on every host.
- **OpenBao's Transit engine**, with the control plane building the certificates.
  The keys would be just as safe, but the limits in point 3 could not be enforced
  there, because Transit signs any bytes.
- **Sign the control plane in with its SPIFFE certificate** in place of a secret.
  Better, but OpenBao would need SPIRE's roots, which change every few days and
  which the Compose stack does not publish. It can replace the secret later
  without touching anything else.
