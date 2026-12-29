# Instance metadata and VM bootstrap

This page covers how a VM gets its cloud-init configuration, how to choose the
source, and how to move a VM from one source to the other.

| Source | Default for | How the guest is configured |
| --- | --- | --- |
| Instance metadata service (`imds`) | x86_64 QEMU VMs | The seed ISO holds the hostname, the network configuration, and the address of the user data on `169.254.169.254`. The guest fetches its SSH keys and user data from the agent once the network is online. |
| Seed ISO (`iso`) | ARM64 QEMU and Firecracker VMs | The complete, immutable cloud-init payload is written to the ISO. |

Choose the source in the create-VM dialog under **Guest Setup → Guest bootstrap
source**, with `strato vm create --metadata-source iso|imds`, or with
`metadataSource` in the create API request. Use the seed ISO when an image
cannot fetch its user data over the network.

A VM using IMDS must keep **Serve instance metadata to this VM** enabled and
must attach to at least one network with metadata enabled.

## S3 credentials

If the VM was [given buckets](../deployment/object-storage.md#let-a-vm-use-a-bucket-without-a-key), the
metadata service has temporary credentials for them where EC2 has those of an instance's role. AWS SDKs
find them there without any setup.

## The source is fixed at creation

The source determines the contents of the seed ISO and what cloud-init
discovers at first boot, so it cannot be changed in place. Every VM keeps the
value stored when it was created; upgrading Strato never rewrites it or
regenerates seed media. To change it, replace the VM.

## Move an existing VM to IMDS

1. Record the VM's image, sizing, networks, security groups, SSH keys, user
   data, and attached data volumes.
2. Create a replacement QEMU VM from the same image with the source set to
   **Instance metadata service** (`imds`).
3. Restore or copy application data through your normal backup workflow, and
   reattach any durable data volumes that should move to the replacement.
4. Start the replacement and verify cloud-init before moving traffic:

   ```bash
   sudo cloud-init status --wait --long
   sudo cloud-init query --all
   sudo grep -F 169.254.169.254 /var/log/cloud-init.log
   ```

   The status must finish successfully, the query must report the replacement
   VM's instance ID and hostname, and the log must show that user data was
   fetched from `169.254.169.254`. The query and logs can contain user data,
   SSH keys, and a per-VM capability in the full seed URL; redact them before
   sharing the output.
5. Move service traffic to the replacement. Delete the old VM only after the
   replacement and its data have been verified.

IMDS metadata can change while a VM is running, but cloud-init does not
continuously reapply it. A guest sees updated annotations (published as
instance tags) and SSH keys the next time its datasource runs, such as after a
reboot or an explicit cloud-init clean and rerun. A changed hostname reaches the
guest when Strato next starts the VM, not when the guest restarts itself. Use a guest agent when an update must take
effect immediately.

## Repair a VM that lost network settings

An IMDS-backed VM whose seed was written by an outdated agent can lose part of
its network configuration at its first restart: the IPv6 routes to the
metadata service and to the network's resolver, and the configuration of every
interface after the first. cloud-init does not rewrite the network
configuration of an instance it already knows, so repair it by hand:

1. Update the agent.
2. Stop and start the VM in Strato so that it gets a new seed.
3. Inside the guest, run:

   ```bash
   sudo rm /var/lib/cloud/data/instance-id
   sudo reboot
   ```

cloud-init applies the network configuration again at that boot. It keeps the
SSH host keys and does not repeat its other first-boot steps.
