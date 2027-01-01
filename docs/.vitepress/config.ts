import { defineConfig } from 'vitepress'

export default defineConfig({
  title: 'lok8s',
  description: 'Kubernetes deployment framework — same workflow from local dev to production',
  // Served from the apex custom domain lok8s.io (Pages cname) — so base is '/',
  // NOT '/lok8s/'. With a project-pages base, every asset 404s at the apex and
  // the site renders unstyled. The CNAME is pinned in docs/public/CNAME.
  base: '/',
  cleanUrls: true,
  lastUpdated: true,
  sitemap: {
    hostname: 'https://lok8s.io/',
  },
  // Defensive net: nothing under docs/internal/ is part of this site.
  // Keep this exclude so a stray internal/** file can never ship to the
  // public site by accident.
  srcExclude: ['internal/**'],
  head: [
    ['meta', { name: 'theme-color', content: '#89DCEB' }],
    ['link', { rel: 'icon', type: 'image/svg+xml', href: '/logo.svg' }],
    ['meta', { property: 'og:title', content: 'lok8s — Kubernetes from laptop to production' }],
    ['meta', { property: 'og:description', content: 'One CLI, one folder convention, the same workflow from local kind clusters to bare-metal production.' }],
  ],
  themeConfig: {
    logo: '/logo.svg',
    editLink: {
      pattern: 'https://github.com/kernpilot/lok8s/edit/main/docs/:path',
      text: 'Edit this page on GitHub',
    },
    footer: {
      message: 'Released under the MIT License.',
      copyright: 'Copyright © 2025-present kernpilot',
    },
    outline: { level: [2, 3] },
    nav: [
      { text: 'Guide', link: '/guide/' },
      { text: 'Reference', link: '/reference/cli' },
      { text: 'Releases', link: '/releases/v0.17.0' },
      {
        text: 'GitHub',
        link: 'https://github.com/kernpilot/lok8s',
      },
    ],
    sidebar: {
      '/guide/': [
        {
          text: 'Introduction',
          items: [
            { text: 'Getting Started', link: '/guide/' },
            { text: 'Concepts', link: '/guide/concepts' },
            { text: 'The Toolchain (b.yaml)', link: '/guide/toolchain' },
            { text: 'Addons', link: '/guide/addons' },
          ],
        },
        {
          text: 'Workflows',
          items: [
            { text: 'Local Dev with Tilt', link: '/guide/local-dev' },
            { text: 'Connect an AI agent (lo mcp)', link: '/guide/mcp' },
            { text: 'Local AI (lo chat)', link: '/guide/lo-chat' },
            { text: 'Services Configuration', link: '/guide/services' },
            { text: 'Testing', link: '/guide/testing' },
            { text: 'Secrets', link: '/guide/secrets' },
            { text: 'Shared Registries', link: '/guide/shared-registries' },
            { text: 'Deploying to Clusters', link: '/guide/deployment' },
          ],
        },
        {
          text: 'Production',
          items: [
            { text: 'CAPI Clusters', link: '/guide/capi' },
            { text: 'Bare Metal (Hetzner Robot)', link: '/guide/bare-metal' },
            { text: 'Cloud-Init', link: '/guide/cloud-init' },
            { text: 'Networking & Ingress', link: '/guide/networking' },
            { text: 'Security', link: '/guide/security' },
            { text: 'Security Audit (lo audit)', link: '/guide/audit' },
            { text: 'Backups', link: '/guide/backups' },
            { text: 'Disaster Recovery', link: '/guide/recover' },
            { text: 'The Operator', link: '/guide/operator' },
            { text: 'Cluster Inventory', link: '/guide/inventory' },
            { text: 'kubehz Platform', link: '/guide/kubehz' },
          ],
        },
      ],
      '/reference/': [
        {
          text: 'Reference',
          items: [
            { text: 'CLI', link: '/reference/cli' },
            { text: 'CLI commands (generated)', link: '/reference/cli-commands' },
            { text: 'Spec Files', link: '/reference/specs' },
            { text: 'services.yaml + lok8s.yaml Schema', link: '/reference/schema' },
            { text: 'Kind Contract', link: '/reference/kind-contract' },
            { text: 'Kustomize Plugins', link: '/reference/kustomize-plugins' },
            { text: 'The Go lo Binary', link: '/reference/go-migration' },
          ],
        },
      ],
      '/releases/': [
        {
          text: 'Releases',
          items: [
            { text: 'v0.17.0', link: '/releases/v0.17.0' },
            { text: 'v0.16.1', link: '/releases/v0.16.1' },
            { text: 'v0.16.0', link: '/releases/v0.16.0' },
            { text: 'v0.15.3 (not released)', link: '/releases/v0.15.3' },
            { text: 'v0.15.2', link: '/releases/v0.15.2' },
            { text: 'v0.15.1', link: '/releases/v0.15.1' },
            { text: 'v0.15.0', link: '/releases/v0.15.0' },
            { text: 'v0.14.1', link: '/releases/v0.14.1' },
            { text: 'v0.14.0', link: '/releases/v0.14.0' },
            { text: 'v0.13.0', link: '/releases/v0.13.0' },
            { text: 'v0.12.0', link: '/releases/v0.12.0' },
            { text: 'v0.11.1', link: '/releases/v0.11.1' },
            { text: 'v0.11.0', link: '/releases/v0.11.0' },
            { text: 'v0.10.1', link: '/releases/v0.10.1' },
            { text: 'v0.10.0', link: '/releases/v0.10.0' },
            { text: 'v0.9.2', link: '/releases/v0.9.2' },
            { text: 'v0.9.1', link: '/releases/v0.9.1' },
            { text: 'v0.9.0', link: '/releases/v0.9.0' },
            { text: 'v0.8.0', link: '/releases/v0.8.0' },
            { text: 'v0.7.9', link: '/releases/v0.7.9' },
            { text: 'v0.7.8', link: '/releases/v0.7.8' },
            { text: 'v0.7.7', link: '/releases/v0.7.7' },
            { text: 'v0.7.6', link: '/releases/v0.7.6' },
            { text: 'v0.7.5', link: '/releases/v0.7.5' },
            { text: 'v0.7.4', link: '/releases/v0.7.4' },
            { text: 'v0.7.3', link: '/releases/v0.7.3' },
            { text: 'v0.7.2', link: '/releases/v0.7.2' },
            { text: 'v0.7.1', link: '/releases/v0.7.1' },
            { text: 'v0.7.0', link: '/releases/v0.7.0' },
            { text: 'v0.5.0', link: '/releases/v0.5.0' },
            { text: 'v0.4.1', link: '/releases/v0.4.1' },
            { text: 'v0.4.0', link: '/releases/v0.4.0' },
            { text: 'v0.3.1', link: '/releases/v0.3.1' },
            { text: 'v0.3.0', link: '/releases/v0.3.0' },
          ],
        },
      ],
    },
    search: {
      provider: 'local',
    },
    socialLinks: [
      { icon: 'github', link: 'https://github.com/kernpilot/lok8s' },
    ],
  },
})
