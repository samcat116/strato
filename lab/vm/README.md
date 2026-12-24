# VM identity on the kernel's vsock

`VMIdentityLab.swift` runs the agent's own `VMGuestIdentityService` against a real Ubuntu 24.04 VM. `run.sh` boots the VM
with QEMU and `vhost-vsock-pci`; cloud-init installs the daemon from the test release in `www/` with the build's own
installer, and an unmodified go-spiffe client (`../../guest-identity-vm/go/client`) watches its certificate. Certificates
are made by the test. No control plane, agent, libvirt or host network is used. Never commit the Swift file.

It checks: first-boot install, "not issued yet", first certificate, three rotations, off (nothing served, the daemon still
reads as connected) and on, the VM moved away and back, daemon stopped (absent) and started, reboot, an orderly agent
restart, an agent process that dies and its successor, no secret in user data, and power off (absent).

Status 2026-12-24 15:25 UTC: in an emulated host with the kernel's vhost_vsock, the service listens and the VM boots into
cloud-init; the checks themselves have not run through yet, so a failure can also be the script's.

## On a host with KVM (cloudy: ask the coordinator first)

1. In a separate checkout of connect-guest-certificates, copy VMIdentityLab.swift to agent/Tests/StratoAgentSPIFFETests and
   run `swift build --package-path agent --build-tests`.
   (Building only the runner is enough; the host needs qemu-system-x86_64, genisoimage, openssl, ssh and python3.)
2. Get the Ubuntu 24.04 cloud image (noble-server-cloudimg-amd64.img) and check its SHA-256 against Ubuntu's list.
3. As root, with an empty LAB_WORK that has 5 GB free:
   `LAB_BIN=agent/.build/debug/StratoAgentSPIFFETests-test-runner LAB_IMAGE=... LAB_WORK=... ./run.sh`
4. Pass: the last line is "VM LAB PASSED". On a failure, look at console.log and first.log in LAB_WORK.
Expect 5 to 10 minutes in total. Log lines start with LAB, and firstProcess ends with "PASSED FIRST", secondProcess with
"PASSED ALL".
5. Clean up: remove LAB_WORK (it holds throwaway keys).

Before starting anything, it stops with "LAB NOT RUN" if something listens on vsock port 1025 (only one process per host
can; do not stop a live agent for this), if another VM holds the context ID (default 2147480100, set LAB_CID), or if a tool
or module is missing. It loads no modules. While it runs, any other VM on the host that dials port 1025 reaches the test,
is logged as a "stranger" and gets nothing. On exit it stops only the processes it started. The VM has no network except
the test web server and an SSH port on 127.0.0.1.

`www/` is built from the daemon in trail 217 (commit 2f20bcfe). The aarch64 archive holds the x86_64 binary: it is only
there to make the release complete.
