---
layout: home
---

## Install the control plane

One Linux host with Docker is enough to start. The first person to register
becomes the system administrator.

```bash
git clone https://github.com/samcat116/strato.git
cd strato/deploy/compose
./setup.sh            # generates .env with strong random secrets
docker compose up -d
```

Then open `http://localhost`, register, and
[enroll your first host](/deployment/agents). For a cluster, use the
[Helm chart](/deployment/kubernetes).

## What runs where

| | Linux host | Mac, for development |
|---|---|---|
| Virtual machines | QEMU/KVM through libvirt | Apple Virtualization |
| Sandboxes | Firecracker | Not available |
| Networking | OVN and Open vSwitch | NAT only |

## Every page

<PageIndex />
