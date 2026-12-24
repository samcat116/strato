Throwaway branch: a test of guest certificates on a real KVM host. Never merge it; delete it after the run.

`sandbox-prepare.sh WORK` builds everything in containers and writes only to WORK.
`sandbox-run.sh WORK TEST` runs one test (lifecycle, pauseCycles or suspension) in a privileged container with its own
process, network, mount and cgroup namespaces, so the host's own sandboxes are never visible to it.
