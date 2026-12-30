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
sandbox. The policies that name you determine which actions and
resources you can see; see [IAM and permissions](../deployment/iam.md).

To find a VM, project, or folder across organizations, open search with
**Ctrl+K** or **⌘K**, select **Search all organizations**, and type at least
two characters. Opening a result switches to its organization.

## Prepare and create a workload

For a VM, use the [first VM checklist](./getting-started.md#create-your-first-vm):
a ready image with compatible artifacts, an online agent with capacity, and a
network for each interface. Agent enrollment and site networking are operator
tasks. Image import and network creation require the corresponding permissions.

Sandboxes boot from an OCI image and need an online Linux agent with
Firecracker. See [sandboxes](../architecture/sandboxes.md) for the lifecycle
and limits, and [Work with a sandbox](./getting-started.md#work-with-a-sandbox)
for the CLI.

Use **Hostname** during VM creation to reserve a specific DNS label. Leaving it
blank lets Strato choose a unique label from the VM name. For a sandbox,
**Environment** selects the project's quota scope. **Start after creation**
requests a running sandbox immediately.

To copy a sandbox, open **Snapshots** and choose **Fork**. You can set the
destination project, environment, idle timeout, and resource class. A networked
sandbox needs a destination network when changing projects. Use **Customize
individual copies** to override names or variables for specific copies.

Creation and lifecycle actions are asynchronous. The API accepts the request,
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

## Give access with policies

A policy says what is allowed or blocked, for whom, where, and until when. One
policy can name several people, groups, VMs, sandboxes and service accounts,
and several places. You need permission to set policies at each place.

1. Open **Access**, **Policies** and choose **Create Policy**. On a project,
   folder, VM or other resource, **Create Policy** starts with that place.
2. Fill in the form, or write the file beside it. They are the same policy.
3. Read **What this policy does**, then save.

![A policy in the editor, with the form on the left and its file and summary on the right](./images/policy-editor.png)

A policy covers everything inside its places. A block wins over every allow,
for admins too, unless it names them as exceptions. A policy that ends stops
by itself, at the end of its last day.

To see who can reach something, open its **Access** tab or section, or choose
the key in its row. To see what somebody can reach, choose the key in their row
on **Members** or **Groups**. The [command line](./cli.md) has the same policies.

When Strato refuses something, it says which permission it takes and why you
don't have it. If a policy blocks it, only those who may read the policies
there see which one. To find out for somebody else, choose **Check Access** on
the resource's **Access** tab, then pick the person or machine and the
permission. The answer names the policies that allow or block it.

Policies written in Cedar are on **Custom Policies**.

### Match on labels

Instead of a name, choose a label in **Who**. It stands for everyone and
everything in the groups that carry it, also those added later. Beside a place,
**Only With a Label** limits the policy to what has a label there. **Has the same
label as who asks** lets one policy give each team what has that team's
label.

Labels aren't inherited: a VM doesn't have the labels of its project. So a block
with a label asks what to do with resources that have no such label. Blocking them
is the safe choice, since nobody can get around the block by leaving a label out.

When you create something, you can give it the labels that your groups have, even
if you may not change labels. If a policy in the project goes by one of them, the
form fills it in, so that you can use what you create.

### Put people and machines in a group

A group gives several people and machines the same access. Open **Access**,
**Groups** and choose **Manage** in a group's row. Add people from the list, and
VMs, sandboxes or service accounts by name. A policy that names the group counts
for all of them from their next request.

Choose the tag in a group's row to give it labels, such as `team` = `payments`.
Everyone and everything in the group then carries them. **Members** shows which
labels each person has, and from which groups.

A group that your identity provider fills says so in its row. Change its people
at the provider. It takes no machines: make another group for them, and name
both in the policy.

## Check usage and access

- On **Quotas**, choose **View usage** to compare reservations with actual
  usage and see VM counts by environment and status. **Organization report**
  shows inventory and quota compliance. Inventory follows your visibility.
  Each quota includes all usage within its scope.
- On **Check Access**, see who can do something, or evaluate up to 50 actions
  for one principal. You need policy read access on each resource. On
  **Groups**, check multiple people to add or remove them together.
- System administrators also have a **System** section for the whole
  installation: every user and organization, the audit log, and authorization
  decisions under **Governance**. On **Workload Registrations**, use
  **Register Workload** to register a standalone SPIFFE identity. Give it access
  with a policy.

## What your installation supports

Features depend on the deployed version and on what the hypervisor hosts
offer: an agent's page lists its hypervisors and capabilities. The
[documentation map](../documentation.md) lists every page.
