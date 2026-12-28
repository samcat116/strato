# Windows Guests

Windows 11 and Windows Server 2025 refuse to install on a machine without
UEFI Secure Boot and a TPM 2.0. Strato offers both as per-VM options
(`secureBoot` and `tpm` on VM create) for QEMU VMs. This page covers what the
hypervisor node needs, what to ask for at create time, and what is still
manual.

## Host prerequisites

The agent can only attach firmware and a TPM that exist on its host. The
[enrollment install script](../deployment/agents.md) installs both. On a host
set up by hand:

```bash
# Debian / Ubuntu hypervisor node
apt install ovmf swtpm swtpm-tools
```

`ovmf` provides the signed EDK2 build (`OVMF_CODE_4M.secboot.fd`) and the
variable store with Microsoft's keys pre-enrolled (`OVMF_VARS_4M.ms.fd`).
Windows validates its bootloader against those keys; an empty variable store
leaves the guest in Secure Boot setup mode with nothing trusted. On Fedora and
RHEL the equivalent files are under `/usr/share/edk2/ovmf/`. For arm64 guests,
install `qemu-efi-aarch64` for the AAVMF pair.

The agent finds the usual distribution locations without configuration.
Override them only if your files live elsewhere, with `firmware_code_path`,
`firmware_vars_template`, `secure_boot_firmware_code_path` and
`secure_boot_firmware_vars_template` in
[`agent/config.toml.example`](https://github.com/samcat116/strato/blob/main/agent/config.toml.example).
Set each firmware pair together or the agent refuses to start: a mismatched
code image and variable store produce a firmware that fails to boot. There is
no `swtpm` path to configure, because libvirt starts and supervises swtpm.

After installing the packages, restart libvirtd and then the agent. libvirtd
caches host capabilities, so it reports no TPM backend until it restarts
(`systemctl restart virtqemud.socket virtqemud`, or `libvirtd` on a monolithic
install), and the agent reports its capabilities when it registers.

## Check whether a node is TPM-capable

A VM that asks for a TPM is placed only on a node that has one to give:

- **UI**: **Agents** → the node → **Capabilities** lists **vTPM**.
- **API**: `GET /api/agents` returns `tpmCapable` per agent.

If no node qualifies, the create fails asynchronously with a message naming
the fix; see [Scheduler](../architecture/scheduler.md). Secure Boot needs no
agent capability: a node without the signed firmware fails the create with an
error.

## Prepare the image

Windows Setup cannot see a virtio-blk disk or a virtio-net NIC without the
virtio drivers. Strato does not inject them, so load them by hand:

1. Upload the Windows installation ISO as an image.
2. Download the [virtio-win driver
   ISO](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/) and
   upload it as a second image.
3. Create the VM from the Windows ISO, then attach the virtio-win image as a
   second, read-only volume before first boot.
4. In Windows Setup, at "Where do you want to install Windows?", choose **Load
   driver** and point it at `viostor\<version>\amd64` on the virtio-win
   volume. Load the NetKVM driver the same way if the installer needs the
   network.

Once Windows is installed with the drivers, the resulting disk image can be
captured and reused without repeating these steps.

## Recommended spec

```json
POST /api/vms
{
  "name": "win-2025",
  "imageId": "…",
  "projectId": "…",
  "cpu": 4,
  "memory": 8589934592,
  "disk": 68719476736,
  "secureBoot": true,
  "tpm": true
}
```

In the create-VM dialog, open **Compute & Storage** and check **Secure Boot**,
**TPM 2.0**, and **Graphics console** under **Virtual hardware**. All three
default off and exist only for QEMU; the API rejects `secureBoot` or `tpm`
for any other hypervisor with a `400`.

Windows Setup is a graphical installer, so it needs the
[graphics console](./graphics-console.md). Drive Setup from the VM's
**Display** tab.

::: warning Fixed at creation
Secure Boot, the TPM, and the graphics console cannot be added to or removed
from an existing VM. Create a new VM instead.
:::

## What the VM gets

- **Secure Boot**: the signed firmware on a `q35` machine with SMM enabled and
  the variable store marked secure, so the guest cannot rewrite the key
  database. The variable store is a per-VM copy (`nvram.fd` in the VM's
  directory), so enrolled keys and UEFI boot entries survive a restart.
- **TPM**: an emulated TPM 2.0, one `swtpm` process per VM. libvirt starts and
  supervises it and keeps its state under `/var/lib/libvirt/swtpm/`. The state
  survives a VM stop and start and an agent restart or upgrade, so nothing
  sealed to the TPM (BitLocker keys included) is lost.

## Limitations

- **QEMU on Linux only.** Firecracker and Apple Virtualization VMs have
  neither Secure Boot nor a TPM.
- **No virtio driver automation.** The driver ISO is attached and loaded by
  hand, per the steps above.
