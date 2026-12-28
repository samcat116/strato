# CPU Types

A VM's CPU type decides which CPU its guest sees. It also decides which hosts can
run the VM, and which hosts it can move to while it runs. CPU types apply to x86
QEMU VMs. Every other VM uses the CPU of its host.

| CPU type | What the guest sees | Where a running VM can move |
| --- | --- | --- |
| `x86-64-v3` (default) | The same features on every host: everything up to AVX2 | Any host of the same vendor that offers the level |
| `x86-64-v2` | As above without AVX, for older hosts | As above |
| `x86-64-v4` | `x86-64-v3` with AVX-512 | As above |
| A QEMU model, such as `EPYC-Milan` | That CPU model | Any host of the same vendor that offers the model |
| `host` | The host's own CPU, with everything it can do | Only a host with the same CPU model |

Keep the default unless you have a reason not to. Choose `host` for software that
needs a feature the levels leave out, for nested virtualization, or for the last
few percent of performance when the VM never has to move.

No VM can move while it runs between an Intel host and an AMD one. Stop it first,
and it starts there with the same level.

## Choose a CPU Type

In the web UI, use **CPU type** on the **Compute & Storage** tab of the Create VM
dialog. With the CLI:

```bash
strato vm cpu-types                                    # what your hosts offer
strato vm create web --image <image> --network <network-id> --cpu-type x86-64-v2
```

In the API, `POST /api/vms` takes `cpuType`, and `GET /api/vm-cpu-types?project_id=<id>`
lists the types that the project's hosts offer. If no host can run the type, the VM's placement fails and the error
says so. An agent's page lists the levels that its host offers.

## Change a CPU Type

Stop the VM, then edit it, or run:

```bash
strato vm set-cpu-type <vm> x86-64-v3
```

The guest sees the new CPU when it starts. Some software, Windows activation for
example, notices the change. The change is refused while the VM runs, while it has
checkpoints, and when its host doesn't offer the type.

VMs that existed before CPU types keep the type `host`. Nothing changes for them
until you change it.

## Limits

- A VM that can grow beyond 960 GiB of memory needs the type `host`. The other
  types address about 1 TiB.
- arm64, Firecracker and Apple Virtualization VMs always have the type `host`.
- Nested virtualization is off in the levels.

## Set the Default

`DEFAULT_VM_CPU_TYPE` on the control plane sets the type of new VMs that name
none: `x86-64-v3` (the default), `x86-64-v2`, `x86-64-v4` or `host`. While no host
at the VM's site offers that type, for example before the agents are updated, new
VMs get `host`.

A site with hosts from before about 2013 (Intel) or 2017 (AMD) should use
`x86-64-v2`, or those hosts stay empty.

## How the Levels Are Defined

The instructions of a level follow the
[x86-64 psABI](https://gitlab.com/x86-psABIs/x86-64-ABI), plus AES. For each
vendor, Strato builds a level from one QEMU model and a fixed list of features,
among them the mitigations for speculative execution attacks. An agent offers a
level only after libvirt confirmed that the host has all of its features. A
released level never changes, so a VM has the same CPU after every restart. The
lists are in `PortableCPU.swift`.
