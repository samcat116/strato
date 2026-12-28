# User guide

Use this path when an operator has already installed Strato. If you are also
setting up the platform, start with [Getting started](./getting-started.md).

## Sign in and select a project

Sign in with your passkey, or the identity provider your operator configured.
Use the URL supplied by your operator: WebAuthn configuration must match the
browser origin. For login failures, see [WebAuthn debugging](../debugging/webauthn.md).

Workloads belong to a project inside an organization, optionally under folders.
Create or select a project in the header switcher before creating a VM or
sandbox. Your role and inherited guardrails determine which actions and
resources you can see. Ask an administrator for the required access; see
[IAM and permissions](../deployment/iam.md) for the model and configuration.

To find a VM, project, or folder across organizations, open search with
**Ctrl+K** or **⌘K**, select **Search all organizations**, and type at least
two characters. Opening a result switches to its organization.

## Prepare and create a workload

For a VM, use the [first VM checklist](./getting-started.md#create-your-first-vm):
a ready image with compatible artifacts, an online agent with capacity, and a
network for each interface. Agent enrollment and site networking are operator
tasks. Image import and network creation require the corresponding permissions.

For disposable OCI-based workloads, see [sandboxes](../architecture/sandboxes.md)
for the supported lifecycle and constraints. Sandboxes require a Linux
Firecracker agent; an OCI image alone does not supply a hypervisor.

Use **Hostname** during VM creation to reserve a specific DNS label. Leaving it
blank lets Strato choose a unique label from the VM name. For a sandbox,
**Environment** selects the project's quota scope. **Start after creation**
requests a running sandbox immediately.

To copy a sandbox, open **Snapshots** and choose **Fork**. You can set the
destination project, environment, idle timeout, and resource class. A networked
sandbox needs a destination network when changing projects. Use **Customize
individual copies** to override names or variables for specific copies.

Creation and lifecycle actions are asynchronous. The UI follows the target
generation until the agent reports convergence or an error. A successful API
acceptance is not evidence of a booted guest. Use the displayed conditions and
[logs](../deployment/logging.md) when a workload fails to converge.

## Connect and provision

- [Instance metadata and bootstrap](./instance-metadata.md) explains cloud-init,
  metadata access, and compatibility choices.
- [Graphics consoles](./graphics-console.md) covers the optional graphical
  console; enable it at VM creation.
- [CPU types](./cpu-types.md) covers which CPU a VM sees and which hosts it can move to.
- [Windows guests](./windows-guests.md) covers firmware, TPM, and image requirements.
- [CLI setup](./getting-started.md#install-the-cli) covers sign-in and shell usage.
  [API reference](../api-reference.md) is the entry point for integrations.

SSH reachability depends on the network, routing, and security groups configured
for your VM. A console opening successfully does not prove external network
access. Ask the operator to check [networking](../architecture/networking.md)
when addresses exist but connections fail.

## Run a command and read its output

Open a workload and choose **Run command**. Enter a JSON array such as
`["/usr/bin/id", "-u"]`. Each array item is a separate argument. Add a working
directory or environment variables as needed. A running VM needs the guest
agent enabled and permission to run recorded commands. VM arguments and
output are recorded, so keep secrets out of them.

![VM Run command dialog with the program and its argument entered separately](./images/run-command.png)

A suspended sandbox wakes first. You can set a timeout and a combined output
limit for standard output and standard error. Closing the dialog does not
cancel a command. If a request loses its connection, check the workload before
retrying to avoid repeating an action.

## Check usage and access

- On **Quotas**, choose **View usage** to compare reservations with actual
  usage and see VM counts by environment and status. **Organization report**
  shows inventory and quota compliance. Inventory follows your visibility.
  Each quota includes all usage within its scope.
- On **Roles**, choose **Check permissions** to evaluate up to 50 actions for
  a principal. You need policy read access on each resource. On **Groups**,
  check multiple people to add or remove them together.
- System administrators can use **Register identity** on **Workload Identity**
  to register a standalone SPIFFE identity. Grant project roles separately.
  In **Governance**, use **Older** to browse earlier authorization decisions.

## Understand the limits

The [documentation map](../documentation.md) separates current behavior from
proposals, gated features, and cutover procedures. A design document is not a
promise that a feature is enabled on your installation. Operators should confirm
the deployed version, host capabilities, and local validation evidence.
