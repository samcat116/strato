# Instance metadata and VM bootstrap

New x86_64 QEMU VMs use the instance metadata service (IMDS) for cloud-init by
default. ARM64 QEMU and Firecracker VMs default to the ISO path. An IMDS-backed
VM's seed ISO contains its hostname, its network configuration, and the address
of its user data on `169.254.169.254`; the guest fetches its SSH keys and user
data from the agent after the network is online.

Choose **Seed ISO** in the create-VM dialog, or pass
`--metadata-source iso` to `strato vm create`, when an image cannot fetch its
user data over the network. This writes the complete, immutable cloud-init
payload to the ISO instead. A VM using IMDS must leave its instance metadata
service enabled and must attach to at least one network with metadata enabled.

## Existing VMs do not change

The default applies only when an x86_64 QEMU VM is created without an explicit
`metadataSource`. Every existing VM keeps the value stored when it was created,
including VMs created before the field existed, which remain on `iso`. Upgrading
Strato never rewrites those rows or regenerates their seed media.

The source cannot be changed in place. It determines the contents of the seed
ISO and the discovery information cloud-init sees at first boot. Changing only
the database value would leave the persisted VM and its seed media disagreeing,
so it is not a supported migration.

## Move an existing VM to IMDS

1. Record the VM's image, sizing, networks, security groups, SSH keys, user
   data, and attached data volumes.
2. Create a replacement QEMU VM from the same image. Select **Instance metadata
   service**, pass `--metadata-source imds`, or set
   `"metadataSource": "imds"` in the create API request.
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
continuously reapply it. A guest sees updated tags and SSH keys the next time
its datasource runs, such as after a reboot or an explicit cloud-init clean and
rerun. A changed hostname reaches the guest when Strato next starts the VM, not
when the guest restarts itself. Use a guest agent when an update must take
effect immediately.

## Repair a VM that lost network settings

Agents built before STR-454 was fixed gave IMDS-backed VMs a seed that
cloud-init's first stage rejects. Those VMs lost part of their network
configuration at their first restart: the IPv6 routes to the metadata service
and the network's resolver, and the configuration of any further interface. A
current agent stops this from happening again, but cloud-init doesn't rewrite
the network configuration of an instance it already knows.

To restore it, update the agent, stop and start the VM in Strato so that it gets
a new seed, then run this inside the guest:

```bash
sudo rm /var/lib/cloud/data/instance-id
sudo reboot
```

cloud-init applies the network configuration again at that boot. It keeps the
SSH host keys and does not repeat its other first-boot steps.
