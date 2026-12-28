# User guide

This guide is for people using an installation an operator already set up. To
install Strato, start with [Getting started](./getting-started.md).

## Sign in and select a project

Sign in with your passkey, or with the identity provider your operator
configured. Use the exact URL your operator gave you: passkeys are bound to
the browser origin. For login failures, see
[WebAuthn debugging](../debugging/webauthn.md).

Workloads belong to a project inside an organization, optionally under
folders. Select a project in the header switcher before creating a VM or
sandbox. Your roles and inherited guardrails determine which actions and
resources you can see; see [IAM and permissions](../deployment/iam.md).

## Prepare and create a workload

For a VM, use the [first VM checklist](./getting-started.md#create-your-first-vm):
a ready image with compatible artifacts, an online agent with capacity, and a
network for each interface. Agent enrollment and site networking are operator
tasks. Image import and network creation require the corresponding permissions.

Sandboxes boot from an OCI image and need an online Linux agent with
Firecracker. See [sandboxes](../architecture/sandboxes.md) for the lifecycle
and limits, and [Work with a sandbox](./getting-started.md#work-with-a-sandbox)
for the CLI.

Create and lifecycle actions are asynchronous. The API accepts the request,
and the UI follows the workload until the agent reports convergence or an
error. Use the displayed conditions and [logs](../deployment/logging.md) when
a workload fails to converge.

## Connect and provision

- [Instance metadata and bootstrap](./instance-metadata.md) explains cloud-init,
  metadata access, and compatibility choices.
- [Graphics consoles](./graphics-console.md) covers the optional graphical
  console; enable it at VM creation.
- [CPU types](./cpu-types.md) covers which CPU a VM sees and which hosts it can move to.
- [Windows guests](./windows-guests.md) covers firmware, TPM, and image requirements.
- [CLI setup](./getting-started.md#install-the-cli) covers installation and
  sign-in. The [API reference](../api-reference.md) is the entry point for
  integrations.

SSH reachability depends on the network, routing, and security groups of your
VM. An open console does not prove external network access. Ask your operator
to check [networking](../architecture/networking.md) when a VM has addresses
but connections fail.

## What your installation supports

Features depend on the deployed version and on what the hypervisor hosts
offer: an agent's page lists its hypervisors and capabilities. The
[documentation map](../documentation.md) lists every page.
