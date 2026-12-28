# Host memory density profile

An operator can opt a Linux hypervisor host into compressed swap (zram or zswap) with an NVMe
fallback, `madvise` transparent huge pages, and, on single-tenant hosts, KSM. This page covers
installing, changing, and removing the profile, and what the agent reports about it.

::: warning Opt-in
No profile is installed by default, and the repository test suite does not tune a live host.
Validate the profile on a drained, disposable host before production use
(see [Verify under pressure](#verify-under-pressure)).
:::

## How it works

- The profile is host bootstrap policy, not desired state. A root helper,
  `deploy/agent/host-memory-profile.py`, applies it and installs a systemd oneshot unit that
  reapplies it at boot, before the agent starts.
- The agent only observes. It reads the profile and the effective kernel state. It never writes
  sysfs, activates swap, or starts KSM, and no API enables any of these.
- While the profile is unhealthy or its observation is stale, the agent's dependency health fences
  every hypervisor backend on the host, including Firecracker and sandboxes without networking.
  A failed boot-time application is such a failure. It does not affect agent authentication.

## Before you start

1. **Drain the host.** Drain before installing, disabling, or changing the profile or its tenant
   classification, and keep it drained until the next observation is healthy.
2. **Choose the tenant class.** `single` asserts that every workload on the host belongs to one
   trust boundary. Do not use it on a shared site. KSM is allowed only with `single`; the helper
   and the agent both reject `ksm: true` with `multi`.
3. **Prepare the NVMe fallback.** Create an NVMe swap partition or a fully allocated swap file on
   NVMe and write its swap signature. The helper checks the signature and the backing device. It
   never creates, formats, resizes, deletes, or discards the fallback. Device-mapper, RAID, and
   other indirect backing devices are rejected.
4. **Prepare the compressed tier.**
   - zram: load the `zram` module and leave `zram0` unused. The helper refuses a device that is
     already initialized, and installs a modules-load file so the module loads at boot.
   - zswap: the zswap module and its controls must already exist.
5. Systemd and Python 3 are required. THP must support `madvise`.

Existing operator swaps stay enabled. A zram profile is rejected if another swap has priority 100
or higher. A missing control fails with the exact sysfs path.

## Profile

```json
{
  "tier": "zram",
  "tenant_class": "multi",
  "nvme_swap": "/dev/nvme0n1p1",
  "zram_bytes": 1073741824,
  "require_mglru": true
}
```

| Key | Values | Default | Meaning |
| --- | --- | --- | --- |
| `tier` | `zram`, `zswap` | required | Compressed tier |
| `tenant_class` | `single`, `multi` | required | Trust boundary of the host's workloads |
| `nvme_swap` | absolute path | required | Prepared NVMe swap device or file |
| `zram_bytes` | 1 MiB–1 TiB, a multiple of the host page size | 1 GiB | zram device size |
| `zswap_pool_percent` | 1–50 | 20 | zswap pool limit |
| `require_mglru` | boolean | `false` | Fail unless the MGLRU main enable bit (`0x1`) is set |
| `ksm` | boolean | `false` | Enable KSM; `single` hosts only |
| `ksm_pages_to_scan` | 1–1000 | 100 | KSM scan batch size |
| `ksm_sleep_millisecs` | 50–60000 | 100 | KSM pause between batches |

Unknown keys are rejected. Explicit hugepages are outside this profile.

The KSM settings bound scan work and frequency. They are not a CPU quota for the kernel thread, so
watch CPU pressure and reduce scanning if workload latency regresses. The agent checks that the
running scanner matches them.

## Install

Run the helper from the same checkout or release as the agent installer:

::: code-group

```sh [Helper]
sudo python3 deploy/agent/host-memory-profile.py install --config /path/to/profile.json
```

```sh [Agent installer]
sudo deploy/agent/install.sh \
  --host-memory-profile /path/to/profile.json \
  --host-memory-tool /path/to/host-memory-profile.py
```

:::

Installing copies the helper to `/usr/local/libexec/strato-host-memory-profile`, writes the
configuration to `/etc/strato/host-memory-profile.json` (root-only), and enables
`strato-host-memory-profile.service`.

The helper writes a root-only recovery journal to `/var/lib/strato/host-memory-profile.json` before
it changes the host, and a process lock serializes `install`, `apply`, and `disable`. Applying the
same profile twice keeps the original baseline and does not reformat or reactivate an active swap.
To change a profile, disable it first.

## What the profile sets

| Setting | Applied policy | On disable |
| --- | --- | --- |
| zram | Owned `zram0`, label `strato-density`, swap priority 100, initialized at boot | Swap off and reset the profile's device only; refuse a device an operator has replaced |
| zswap | Enabled with the configured pool limit, reapplied at boot | Restore the captured enabled and pool settings |
| NVMe fallback | Activated at priority 10 if it was inactive | Swap off only if the profile activated it; never delete or format it |
| Other swaps | Preserved | Preserved |
| THP | `madvise`, reapplied at boot | Restore the captured THP policy |
| MGLRU | Observed, optionally required; never changed | Never changed |
| KSM | Off unless `ksm: true`; off includes unmerging inherited pages | Always off; restore captured scanner controls, never re-enable inherited KSM |

zram's priority 100 means the kernel fills compressed swap before the priority-10 NVMe fallback.
zswap caches pages in front of its backing swap, so a full or incompressible pool spills to disk
at once.

## Disable

```sh
sudo /usr/local/libexec/strato-host-memory-profile disable
```

Disable removes boot activation, then asks KSM to unmerge (`run=2`).

- While `pages_shared` or `pages_sharing` is nonzero, disable fails with
  `ksm_unmerge_pending_no_hostile_placement`. Retry until both are zero. Only then does the helper
  set `run=0` and remove the journal and configuration. This blocks new placements while pages
  unmerge; it does not move existing workloads.
- Reclassify a host from `single` to `multi`, and install its new profile, only after disable has
  completed.
- `swapoff` can fail under memory pressure. The journal is kept for a retry, and the host must stay
  drained. Rollback never runs `swapoff -a`.

## What the agent reports

The agent's 15-second resource sampler reports the configured profile next to the active tier, the
selected THP mode, KSM state, and a specific reason for any mismatch. A kernel signal that is
missing is reported as unavailable, never as zero. MGLRU's secondary feature bits do not count as
the main enable bit.

Telemetry includes:

- compressed original and used bytes, and their ratio;
- swap-in and swap-out pages per second (the first sample, and a sample after a counter reset, have
  no rate);
- a `swap_thrashing` warning when swap-in and swap-out both rose while memory PSI `full avg10` is at
  least 0.5 percent;
- an `oom_kill` warning when the kernel's `oom_kill` counter rose between samples.

## Verify under pressure

The automated tests use a fixture for tier priority, compressed allocation, swap rates, counter
resets, and the warning boundary. They do not prove kernel behavior. On a drained, disposable Linux
host:

1. Gradually allocate compressible anonymous memory.
2. Inspect `/proc/swaps` and zram `mm_stat`, or `Zswap`/`Zswapped` in `/proc/meminfo`. Compressed
   use should grow before NVMe use.
3. Exceed the compressed tier to exercise spill to NVMe and the thrash warning.
4. Repeat with incompressible memory, and with little free RAM.
