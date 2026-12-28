import { defineConfig } from 'vitepress'

// https://vitepress.dev/reference/site-config
export default defineConfig({
  title: "Strato",
  description: "Fast, secure, and easy to deploy private cloud platform",
  base: '/strato/',

  // Internal agent-tooling config lives under docs/agents/; keep it out of the published site.
  srcExclude: ['agents/**'],

  themeConfig: {
    // https://vitepress.dev/reference/default-theme-config
    logo: '/logo.svg',

    nav: [
      { text: 'Home', link: '/' },
      { text: 'Get Started', link: '/guide/getting-started' },
      { text: 'Users', link: '/guide/user-guide' },
      { text: 'Operators', link: '/deployment/overview' },
      { text: 'Developers', link: '/development/overview' },
      { text: 'References', items: [
        { text: 'Documentation Map', link: '/documentation' },
        { text: 'Architecture', link: '/architecture/overview' },
        { text: 'API', link: '/api-reference' }
      ] }
    ],

    sidebar: [
      {
        text: 'Introduction',
        items: [
          { text: 'Documentation Map', link: '/documentation' },
          { text: 'What is Strato?', link: '/guide/what-is-strato' },
          { text: 'Getting Started', link: '/guide/getting-started' }
        ]
      },
      {
        text: 'User Guides',
        items: [
          { text: 'User Guide', link: '/guide/user-guide' },
          { text: 'CLI Workflows', link: '/guide/cli' },
          { text: 'Storage from the CLI', link: '/guide/cli-storage' },
          { text: 'Instance Metadata', link: '/guide/instance-metadata' },
          { text: 'Graphics Console', link: '/guide/graphics-console' },
          { text: 'CPU Types', link: '/guide/cpu-types' },
          { text: 'Windows Guests', link: '/guide/windows-guests' }
        ]
      },
      {
        text: 'Architecture',
        items: [
          { text: 'Overview', link: '/architecture/overview' },
          { text: 'Control Plane', link: '/architecture/control-plane' },
          { text: 'Agent', link: '/architecture/agent' },
          { text: 'Wire Protocol', link: '/architecture/wire-protocol' },
          { text: 'Frontend', link: '/architecture/frontend' },
          { text: 'Scheduler', link: '/architecture/scheduler' },
          { text: 'Multi-Replica Control Plane', link: '/architecture/multi-replica' },
          { text: 'Networking', link: '/architecture/networking' },
          { text: 'DNS', link: '/architecture/dns' },
          { text: 'Storage', link: '/architecture/storage' },
          { text: 'Distributed Storage (Proposal)', link: '/architecture/distributed-storage' },
          { text: 'Sandboxes', link: '/architecture/sandboxes' },
          { text: 'Sandbox Suspension (Opt-in)', link: '/architecture/sandbox-suspension' },
          { text: 'Resource Classes', link: '/architecture/resource-classes-contract' },
          { text: 'Burstable Runtime', link: '/architecture/burstable-runtime' },
          { text: 'Mutation Idempotency', link: '/architecture/idempotency' },
          { text: 'IAM', link: '/architecture/iam' },
          { text: 'Guest Identity Design', link: '/architecture/guest-identity' },
          { text: 'Webhooks', link: '/architecture/webhooks' },
          { text: 'Agent Updates', link: '/architecture/agent-updates' },
          { text: 'Agent Dependency Management', link: '/architecture/agent-dependency-management' }
        ]
      },
      {
        text: 'Architecture Decisions',
        items: [
          { text: 'ADR 0001: Declarative Agent Protocol', link: '/adr/0001-declarative-agent-protocol' },
          { text: 'ADR 0002: Ceph for Distributed Block Storage', link: '/adr/0002-ceph-for-distributed-block-storage' },
          { text: 'ADR 0003: IMDS Chassis Namespace', link: '/adr/0003-imds-chassis-namespace' },
          { text: 'ADR 0004: Cedar for Authorization', link: '/adr/0004-cedar-for-authorization' },
          { text: 'ADR 0005: Agent Drives libvirt', link: '/adr/0005-agent-drives-libvirt-not-qemu' },
          { text: 'ADR 0006: IMDS Session Auth', link: '/adr/0006-imds-session-auth' },
          {
            text: 'ADR 0007: CoreDNS per Chassis Namespace (superseded)',
            link: '/adr/0007-coredns-per-chassis-namespace',
          },
          {
            text: 'ADR 0008: Resolver in the Host Namespace',
            link: '/adr/0008-resolver-in-host-namespace',
          },
          {
            text: 'ADR 0009: Current Schema Baseline',
            link: '/adr/0009-current-schema-baseline',
          },
          {
            text: 'ADR 0010: Layer Network ACLs with OVN Tiers',
            link: '/adr/0010-layer-network-acls-with-ovn-tiers',
          },
          {
            text: 'ADR 0011: Keep Swift Tests Manual in PR CI',
            link: '/adr/0011-keep-swift-tests-manual-in-pr-ci',
          },
          {
            text: 'ADR 0012: Refuse Checkpoints on Non-qcow2 Disks',
            link: '/adr/0012-refuse-checkpoints-on-non-qcow2-disks',
          },
          {
            text: 'ADR 0013: SPIFFE for the Valkey Hop',
            link: '/adr/0013-spiffe-for-the-valkey-hop',
          },
          {
            text: 'ADR 0014: Ceph RGW for Object Storage',
            link: '/adr/0014-ceph-rgw-for-object-storage',
          },
          {
            text: 'ADR 0015: Agents Move Running VMs Directly',
            link: '/adr/0015-agents-migrate-vms-directly',
          },
          {
            text: 'ADR 0016: Outside DNS Served from Exported Zones',
            link: '/adr/0016-outside-dns-served-from-exported-zones',
          },
          {
            text: 'ADR 0017: Routed Site Uplinks',
            link: '/adr/0017-routed-site-uplinks',
          },
          {
            text: 'ADR 0018: A Key Service for Guest Certificates',
            link: '/adr/0018-key-service-for-guest-certificates',
          },
          {
            text: 'ADR 0019: Sandboxes Share Snapshot Memory Through One File',
            link: '/adr/0019-share-snapshot-memory-through-one-file',
          },
          {
            text: 'ADR 0020: Ceph Volumes Are Cloned From One Stored Image',
            link: '/adr/0020-ceph-volumes-clone-one-image-base',
          },
          {
            text: 'ADR 0021: Volume Snapshots Are Exported as RBD Diffs',
            link: '/adr/0021-export-volume-snapshots-as-rbd-diffs',
          },
          {
            text: 'ADR 0022: Sandbox Previews on Their Own Origin',
            link: '/adr/0022-sandbox-previews-on-their-own-origin',
          },
          { text: 'Authorization Edge Audit (July 2026)', link: '/architecture/authorization-edge-audit' }
        ]
      },
      {
        text: 'API',
        items: [
          { text: 'API Reference', link: '/api-reference' }
        ]
      },
      {
        text: 'Development',
        items: [
          { text: 'Developer Guide', link: '/development/overview' },
          { text: 'Local Development', link: '/development/local-development' },
          { text: 'End-to-End Testing', link: '/development/e2e-testing' },
          { text: 'Code Review', link: '/development/code-review' },
          { text: 'Troubleshooting Kubernetes', link: '/development/troubleshooting-k8s' }
        ]
      },
      {
        text: 'Deployment and Operations',
        items: [
          { text: 'Overview', link: '/deployment/overview' },
          { text: 'Docker Compose', link: '/deployment/docker-compose' },
          { text: 'Kubernetes (Helm)', link: '/deployment/kubernetes' },
          { text: 'Agents', link: '/deployment/agents' },
          { text: 'Ceph Storage', link: '/deployment/ceph' },
          { text: 'Key Service', link: '/deployment/key-service' },
          { text: 'Guest Identity', link: '/deployment/guest-identity' },
          { text: 'Hosts With One Network Card', link: '/deployment/single-nic-ovn' },
          { text: 'Resolving Names from Outside', link: '/deployment/outside-dns' },
          { text: 'Sandbox Previews', link: '/deployment/sandbox-previews' },
          { text: 'Host Memory Profile (Opt-in)', link: '/deployment/host-memory-profile' },
          { text: 'IAM & Permissions', link: '/deployment/iam' },
          { text: 'Health Checks & Controlled Deploys', link: '/deployment/health-checks' },
          { text: 'Rate Limiting', link: '/deployment/rate-limiting' },
          { text: 'Logging', link: '/deployment/logging' },
          { text: 'Audit Logging', link: '/deployment/audit-logging' },
          { text: 'Shared Signals (SSF)', link: '/deployment/shared-signals' },
          { text: 'Observability', link: '/deployment/observability' }
        ]
      },
      {
        text: 'Cutovers and Validation',
        collapsed: true,
        items: [
          { text: 'QEMU Block Policy Benchmark', link: '/operations/qemu-block-policy-benchmark' }
        ]
      },
      {
        text: 'Debugging',
        items: [
          { text: 'WebAuthn Debugging', link: '/debugging/webauthn' }
        ]
      }
    ],

    socialLinks: [
      { icon: 'github', link: 'https://github.com/samcat116/strato' }
    ],

    search: {
      provider: 'local'
    },

    editLink: {
      pattern: 'https://github.com/samcat116/strato/edit/main/docs/:path',
      text: 'Edit this page on GitHub'
    },

    footer: {
      message: 'Released under the Functional Source License (FSL-1.1-MIT).',
      copyright: 'Copyright © 2025 Strato Contributors'
    }
  }
})
