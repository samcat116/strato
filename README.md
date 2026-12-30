# Strato

[![Build Status](https://github.com/samcat116/strato/actions/workflows/build.yaml/badge.svg)](https://github.com/samcat116/strato/actions/workflows/build.yaml)
[![License: FSL-1.1-MIT](https://img.shields.io/badge/License-FSL--1.1--MIT-blue.svg)](LICENSE.md)
[![Swift 6.4](https://img.shields.io/badge/Swift-6.4%2B-orange.svg)](https://swift.org)

Strato is a private cloud platform: a control plane, hypervisor agents, a web
UI, and a CLI that give you virtual machines, microVM sandboxes,
software-defined networking, and fine-grained access control on your own
hardware.

Documentation: <https://samcat116.github.io/strato/>

## Features

- **Virtual machines** on QEMU/KVM through libvirt: cloud-init, snapshots and
  checkpoints, online resize, live migration, serial and graphics consoles,
  Secure Boot and vTPM.
- **Sandboxes**: disposable Firecracker microVMs booted from OCI images, with
  exec, file copy, port forwarding, snapshots, and fork.
- **Networking** on OVN/OVS: multi-node overlay networks, security groups,
  network ACLs, floating IPs, IPv6 with optional IPv4, and DNS.
- **Identity and access**: passkey (WebAuthn) login, API keys, optional
  OIDC/SCIM federation, and built-in Cedar-based IAM over an
  organization → folder → project hierarchy.
- **Agent identity**: agents authenticate only with SPIFFE/SPIRE X.509 SVIDs
  over mTLS.

## Status

Strato is pre-1.0 and under active development. Workloads run on Linux
hypervisors with KVM. macOS is for control-plane, CLI, and agent development.

## Quick start

On a single host with Docker Engine and the Compose plugin:

```bash
git clone https://github.com/samcat116/strato.git
cd strato/deploy/compose
./setup.sh            # writes .env with generated secrets
docker compose up -d
```

Open `http://localhost` and create the first account, which becomes the system
administrator. Then follow [Getting started](docs/guide/getting-started.md) to
enroll a hypervisor and create a VM.

| To | Read |
| --- | --- |
| Deploy on one host | [Docker Compose](docs/deployment/docker-compose.md) |
| Deploy on Kubernetes with Helm | [Kubernetes](docs/deployment/kubernetes.md) |
| Add hypervisor hosts | [Deploying agents](docs/deployment/agents.md) |
| Use an existing installation | [User guide](docs/guide/user-guide.md) |
| Understand the design | [Architecture overview](docs/architecture/overview.md) |
| Call the API | [API reference](docs/api-reference.md) |
| Build and test Strato | [Local development](docs/development/local-development.md) |

The [documentation map](docs/documentation.md) lists every page.

## Repository layout

```
strato/
├── control-plane/        # API, database, scheduler, IAM (Swift, Vapor)
│   └── web/              # Next.js web UI
├── agent/                # Hypervisor node agent (Swift)
├── shared/               # Wire protocol and types shared by control plane and agent
├── cli/                  # strato CLI
├── clients/swift/        # Generated Swift API client
├── vendor/SwiftFirecracker/  # Vendored Swift wrapper for the Firecracker API
├── sandbox-guest/        # Guest init and kernel build for sandbox microVMs (Rust)
├── deploy/
│   ├── compose/          # Single-host Docker Compose deployment
│   ├── helm/             # Kubernetes Helm chart
│   ├── agent/            # Agent install and release scripts
│   ├── ovn-central/      # Per-site OVN central services
│   └── frr/              # Notes on reaching floating IPs through FRR
├── scripts/              # Protocol generation and CI helpers
├── tests/                # Cross-package protocol compatibility tests
└── docs/                 # VitePress documentation site
```

## Contributing

Read the [repository guidelines](AGENTS.md) and the
[local development guide](docs/development/local-development.md), which lists
the [checks each kind of change needs](docs/development/local-development.md#validation-scope).
Report bugs in [GitHub issues](https://github.com/samcat116/strato/issues).

## License

Functional Source License 1.1 with MIT Future License. See
[LICENSE.md](LICENSE.md).
