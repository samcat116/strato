import { defineConfig } from 'vitepress'

const guideSidebar = [
  {
    text: 'Introduction',
    items: [
      { text: 'What is Strato?', link: '/guide/what-is-strato' },
      { text: 'Getting Started', link: '/guide/getting-started' }
    ]
  },
  {
    text: 'Using Strato',
    items: [
      { text: 'User Guide', link: '/guide/user-guide' },
      { text: 'CLI Workflows', link: '/guide/cli' },
      { text: 'CI sign-in with OIDC', link: '/guide/ci-oidc' },
      { text: 'Storage from the CLI', link: '/guide/cli-storage' },
      { text: 'Instance Metadata', link: '/guide/instance-metadata' },
      { text: 'Graphics Console', link: '/guide/graphics-console' },
      { text: 'CPU Types', link: '/guide/cpu-types' },
      { text: 'Windows Guests', link: '/guide/windows-guests' }
    ]
  },
  {
    text: 'Reference',
    items: [
      { text: 'API Reference', link: '/api-reference' },
      { text: 'Documentation Map', link: '/documentation' }
    ]
  }
]

const deploymentSidebar = [
  {
    text: 'Install',
    items: [
      { text: 'Overview', link: '/deployment/overview' },
      { text: 'Docker Compose', link: '/deployment/docker-compose' },
      { text: 'Kubernetes (Helm)', link: '/deployment/kubernetes' },
      { text: 'Agents', link: '/deployment/agents' }
    ]
  },
  {
    text: 'Storage and Networking',
    items: [
      { text: 'Ceph Storage', link: '/deployment/ceph' },
      { text: 'Object Storage', link: '/deployment/object-storage' },
      { text: 'Hosts With One Network Card', link: '/deployment/single-nic-ovn' },
      { text: 'Resolving Names from Outside', link: '/deployment/outside-dns' },
      { text: 'Sandbox Previews', link: '/deployment/sandbox-previews' }
    ]
  },
  {
    text: 'Identity and Access',
    items: [
      { text: 'IAM & Permissions', link: '/deployment/iam' },
      { text: 'Guest Identity', link: '/deployment/guest-identity' },
      { text: 'Key Service', link: '/deployment/key-service' },
      { text: 'Shared Signals (SSF)', link: '/deployment/shared-signals' }
    ]
  },
  {
    text: 'Operations',
    items: [
      { text: 'Health Checks & Controlled Deploys', link: '/deployment/health-checks' },
      { text: 'Rate Limiting', link: '/deployment/rate-limiting' },
      { text: 'Logging', link: '/deployment/logging' },
      { text: 'Audit Logging', link: '/deployment/audit-logging' },
      { text: 'Observability', link: '/deployment/observability' },
      { text: 'Host Memory Profile (Opt-in)', link: '/deployment/host-memory-profile' }
    ]
  }
]

const architectureSidebar = [
  {
    text: 'Core',
    items: [
      { text: 'Overview', link: '/architecture/overview' },
      { text: 'Control Plane', link: '/architecture/control-plane' },
      { text: 'Agent', link: '/architecture/agent' },
      { text: 'Wire Protocol', link: '/architecture/wire-protocol' },
      { text: 'Frontend', link: '/architecture/frontend' },
      { text: 'Scheduler', link: '/architecture/scheduler' },
      { text: 'Multi-Replica Control Plane', link: '/architecture/multi-replica' },
      { text: 'Mutation Idempotency', link: '/architecture/idempotency' },
      { text: 'Webhooks', link: '/architecture/webhooks' }
    ]
  },
  {
    text: 'Workloads',
    items: [
      { text: 'Sandboxes', link: '/architecture/sandboxes' },
      { text: 'Sandbox Suspension', link: '/architecture/sandbox-suspension' },
      { text: 'Resource Classes', link: '/architecture/resource-classes-contract' },
      { text: 'Burstable Runtime', link: '/architecture/burstable-runtime' }
    ]
  },
  {
    text: 'Networking and Storage',
    items: [
      { text: 'Networking', link: '/architecture/networking' },
      { text: 'DNS', link: '/architecture/dns' },
      { text: 'Storage', link: '/architecture/storage' }
    ]
  },
  {
    text: 'Identity',
    items: [
      { text: 'IAM', link: '/architecture/iam' },
      { text: 'Guest Identity', link: '/architecture/guest-identity' }
    ]
  },
  {
    text: 'Hosts',
    items: [
      { text: 'Agent Updates', link: '/architecture/agent-updates' },
      { text: 'Agent Dependency Management', link: '/architecture/agent-dependency-management' }
    ]
  }
]

const developmentSidebar = [
  {
    text: 'Development',
    items: [
      { text: 'Developer Guide', link: '/development/overview' },
      { text: 'Local Development', link: '/development/local-development' },
      { text: 'End-to-End Testing', link: '/development/e2e-testing' },
      { text: 'Dagger CI', link: '/development/dagger-ci' },
      { text: 'Code Review', link: '/development/code-review' }
    ]
  },
  {
    text: 'Debugging',
    items: [
      { text: 'Troubleshooting Kubernetes', link: '/development/troubleshooting-k8s' },
      { text: 'WebAuthn', link: '/debugging/webauthn' }
    ]
  }
]

// https://vitepress.dev/reference/site-config
export default defineConfig({
  title: 'Strato',
  description: 'Fast, secure, and easy to deploy private cloud platform',
  base: '/strato/',
  cleanUrls: true,
  lastUpdated: true,

  // Repository-only material: agent tooling guidance, ADRs, proposals, audits.
  srcExclude: ['agents/**', 'internal/**'],

  sitemap: {
    hostname: 'https://samcat116.github.io/strato/'
  },

  head: [['link', { rel: 'icon', type: 'image/svg+xml', href: '/strato/logo.svg' }]],

  // The default GitHub themes are too faint on this site's code backgrounds.
  markdown: {
    theme: { light: 'github-light-default', dark: 'github-dark-default' }
  },

  themeConfig: {
    // https://vitepress.dev/reference/default-theme-config
    logo: '/logo.svg',

    nav: [
      { text: 'Guide', link: '/guide/getting-started', activeMatch: '^/guide/' },
      { text: 'Operate', link: '/deployment/overview', activeMatch: '^/deployment/' },
      { text: 'Architecture', link: '/architecture/overview', activeMatch: '^/architecture/' },
      { text: 'Develop', link: '/development/overview', activeMatch: '^/(development|debugging)/' },
      { text: 'API', link: '/api-reference', activeMatch: '^/api-reference' }
    ],

    // One sidebar per section keeps each list short enough to scan.
    sidebar: {
      '/guide/': guideSidebar,
      '/api-reference': guideSidebar,
      '/documentation': guideSidebar,
      '/deployment/': deploymentSidebar,
      '/architecture/': architectureSidebar,
      '/development/': developmentSidebar,
      '/debugging/': developmentSidebar
    },

    // Reference pages are long; show two heading levels in the page outline.
    outline: { level: [2, 3] },
    externalLinkIcon: true,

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
      copyright: 'Copyright © 2025-present Strato Contributors'
    }
  }
})
