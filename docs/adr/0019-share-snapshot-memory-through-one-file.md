# ADR 0019: Sandboxes share snapshot memory by loading one file, not through a page server

- **Status**: Accepted
- **Date**: 2026-12-24
- **Deciders**: Sam Schmitt
- **Scope**: STR-273 (issue #1252), memory used by sandboxes restored from the same snapshot
- **Affects**: the sandbox runtime, `SandboxSpec` on the agent protocol, warm start, forks

## Context

Sandboxes started from one warm template, or forked from one checkpoint, begin
with identical memory. Each one used to keep its own copy of every page it
touched, because the agent copied the memory file into each jail.

STR-273 proposed a page server: Firecracker hands a userfaultfd (UFFD) to a
separate process, which fills in guest pages as they are touched. The issue asks
for memory that loads lazily, clean pages shared between sandboxes, private
writes, and a crash that affects one sandbox at most. It also asks for a live
prototype before any of it is built.

Firecracker 1.16.1 has two ways to load snapshot memory:

- **`File`** maps the memory file `MAP_PRIVATE`. The kernel reads a page when the
  guest first touches it, and a write gives that guest its own copy. Every
  process that maps the same inode uses the same page-cache pages. A copy or a
  reflink is another inode, with a page cache of its own.
- **`Uffd`** gives the guest anonymous private memory. The page server fills it
  with `UFFDIO_COPY`, which allocates a new page for that guest each time.

So file loads were lazy already, and only the per-jail copy stopped them from
sharing. A page server cannot share: Firecracker has no option to put guest
memory on a shared mapping when it restores through UFFD.

### What the prototype measured

One host restored a 128 MiB guest 1, 10 and 100 times with each approach, three
rounds each. Every guest read 16 MiB of the snapshot's data and checked its
contents, then wrote 4 MiB. The host had an AMD Ryzen 9 8945HX, 29 GB of memory,
NVMe, btrfs, kernel 7.0 and Firecracker 1.16.1. These are the results for 100
guests; where the rounds differed, the range is given.

| 100 guests | One shared file | A copy each (before) | Page server |
|---|---|---|---|
| Page cache | 73 MB | 7,344 MB | 73 MB |
| Read from disk | 73 MB | 7,344 MB | 73 MB |
| Memory the host can't reclaim, after reading | 223 MB | 243 MB | 2,027 MB |
| The same, after writing | 623 MB | 645 MB | 2,027 MB |
| Restored one by one, until all answer | 580–584 ms | 3,338–3,368 ms | 1,092–1,108 ms |
| Restored all at once, until all answer | 85–106 ms | 1,068–1,080 ms | 157–163 ms |
| First touch of a page, median | 1.9 µs | 3.1 µs | 19.9 µs |

- **The gain over copies is page cache, disk reads and speed.** Memory the host
  can't reclaim hardly changes, because an unmodified page was never pinned.
  But under pressure, evicting a copy's cache means reading it again from disk.
- **A single restore gains nothing.** One guest costs the same with the shared
  file and with a copy. The page server is a little slower even then.
- **The page server pins every page it hands out**, and used 2.6 s of CPU time
  for 100 guests (some of it for a check after the measurements).
- No guest saw another's writes, and the file's SHA-256 was unchanged after all
  45 runs. A jailed Firecracker with its own uid loaded the root-owned, read-only
  hard link.

The agent's own code then ran on the same host. Two warm starts of one project
loaded the same inode, and so did two forks of one checkpoint. A sandbox of
another project and one without a scope did not. The guests could not see each
other's files in memory, a fork kept running after its checkpoint was deleted,
and no shared file was left once the sandboxes were gone.

An earlier run in an emulated KVM host also killed the page server. Its guest
froze on the next missing page, while Firecracker stayed alive, held the
descriptor open and reported nothing. The other guest was not affected.

## Decision

Restore through `File`, and give sandboxes that may share memory the same file.
Build no page server.

- **One read-only base per project and snapshot.** The agent copies the memory
  file once into `<jailer chroot base>/.shared-memory/`, owned by root with mode
  0444, and hard-links it into each jail. A jailed Firecracker runs as its own
  uid, so it can read the file and cannot write to it or change its mode.
- **Sharing stays inside a project.** Physically shared pages are a timing side
  channel, even when they are read-only. `SandboxSpec.memory_sharing_scope`
  carries the project id. An agent shares only between equal scopes, and shares
  nothing when the field is absent, so an older control plane changes nothing.
- **The link count is the reference count.** A base with no other link is unused
  and is removed when a sandbox is deleted or the agent starts. Nothing has to be
  recovered after an agent restart. A running guest keeps the file it mapped,
  whatever happens to its name.
- **Falling back is a copy.** If the base can't be made or linked, the sandbox
  gets its own copy, as before. The restore log line says which one happened
  (`sharesMemory`).
- **Deleting a checkpoint deletes its bases**, because they hold the same guest
  data.

## Consequences

- There is no new process, socket, descriptor hand-over or seccomp policy, and
  no health check to go with them. Nothing new can crash.
- There is no lazy-memory host capability either. Every host that runs jailed
  sandboxes can do this.
- On a filesystem without reflinks, a project's second and later sandboxes from
  a snapshot no longer copy its memory at all.
- A suspended sandbox comes back from its own full checkpoint, so it stops
  sharing with the template it started from. Changing that needs checkpoints that
  hold only changed pages.
- Restoring a suspended sandbox still reads its whole checkpoint once, to verify
  its SHA-256 before the load.
- Taking a checkpoint of a sharing sandbox removes the link in its jail. Its
  pages stay shared, but the base may be removed while it still runs. The next
  sandbox then makes a new one.

## Alternatives considered

- **A page server, as STR-273 proposed.** It pins three times the memory of a
  shared file or more, touches new pages ten times slower, and needs a watchdog
  so that a crash can't freeze a guest without anyone noticing. It would make
  sense for memory that is not on the host, such as loading a checkpoint from
  object storage on demand, or for checking each page as it is read.
- **Kernel same-page merging (KSM).** It finds equal pages by scanning, so it
  costs CPU, acts late, and merges across projects unless it is kept from doing so.
- **Sharing one base across all projects.** Warm templates hold no tenant data,
  but the timing channel concerns which pages a neighbour uses, not what they hold.
- **Hard-linking the cached or archived file itself.** Checkpoint verification
  refuses files with more than one link, and one base per project is needed anyway.
