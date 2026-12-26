import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';
import starlightLlmsTxt from 'starlight-llms-txt';

const base = process.env.AFTERTALK_SITE_BASE ?? '/AfterTalk';

export default defineConfig({
  site: 'https://codebutler.github.io',
  base,
  trailingSlash: 'always',
  integrations: [
    starlight({
      title: 'AfterTalk',
      description:
        'Connect modern macOS, Linux, Raspberry Pi, and web browsers to vintage Macintosh computers running System 7, Mac OS 8, and Mac OS 9.',
      logo: {
        src: './src/assets/logo.png',
        alt: 'AfterTalk',
      },
      favicon: '/media/icon-64.png',
      social: [
        {
          icon: 'github',
          label: 'GitHub',
          href: 'https://github.com/codebutler/AfterTalk',
        },
      ],
      editLink: {
        baseUrl: 'https://github.com/codebutler/AfterTalk/edit/main/website/',
      },
      customCss: ['./src/styles/custom.css'],
      head: [
        {
          tag: 'link',
          attrs: { rel: 'preconnect', href: 'https://fonts.googleapis.com' },
        },
        {
          tag: 'link',
          attrs: { rel: 'preconnect', href: 'https://fonts.gstatic.com', crossorigin: '' },
        },
        {
          tag: 'link',
          attrs: {
            rel: 'stylesheet',
            href: 'https://fonts.googleapis.com/css2?family=EB+Garamond:ital,wght@0,400;0,500;0,600;1,400;1,500&family=Instrument+Serif:ital@0;1&display=swap',
          },
        },
        {
          tag: 'meta',
          attrs: {
            property: 'og:image',
            content: 'https://codebutler.github.io/AfterTalk/media/aftertalk-action.png',
          },
        },
        {
          tag: 'meta',
          attrs: {
            name: 'twitter:card',
            content: 'summary_large_image',
          },
        },
      ],
      plugins: [
        starlightLlmsTxt({
          projectName: 'AfterTalk',
          description:
            'Pure-Swift AppleTalk, AFP, PAP, ANA/ARD, NetBoot, ARAP, MacIP, Retro Web Proxy, Program Linking, Serverless P2P, MCP Server, and Classic Mac OS 9 Platinum GUI toolkit for connecting modern computers to vintage Macs (System 7, Mac OS 8, Mac OS 9).',
          customSets: [
            {
              label: 'Getting Started',
              description: 'Overview, installation, setup assistant, and network topologies',
              paths: ['getting-started/**'],
            },
            {
              label: 'Feature Guides (AfterTalk + Classic Mac OS)',
              description:
                'End-to-end guides covering both AfterTalk (GUI/CLI/MCP) and Classic Mac OS steps',
              paths: ['guides/**'],
            },
            {
              label: 'Reference & Automation',
              description: 'Complete CLI reference, MCP server tools, architecture, and troubleshooting',
              paths: ['reference/**'],
            },
          ],
          optionalLinks: [
            {
              label: 'Exhaustive Test Matrix Dashboard',
              url: 'https://codebutler.github.io/AfterTalk/test-matrix/',
              description: 'Live 16-subsystem interop matrix across macOS, Linux, System 7.5.5–Mac OS 9.2.2, and WASI',
            },
            {
              label: 'GitHub Repository',
              url: 'https://github.com/codebutler/AfterTalk',
              description: 'Source code, releases, and reverse-engineered Classic Mac protocol notes',
            },
          ],
        }),
      ],
      sidebar: [
        {
          label: 'Getting Started',
          items: [
            { label: 'Overview', slug: 'getting-started/overview' },
            { label: 'Installation', slug: 'getting-started/installation' },
            { label: 'Setup Assistant & GUI', slug: 'getting-started/setup-assistant' },
            { label: 'Connecting Your Network', slug: 'getting-started/networking' },
          ],
        },
        {
          label: 'Guides',
          items: [
            { label: 'File Sharing & Browsing', slug: 'guides/file-sharing' },
            { label: 'Vintage Printing', slug: 'guides/printing' },
            { label: 'Remote Control & Scripting', slug: 'guides/remote-control' },
            { label: 'Modern Web & MacIP', slug: 'guides/modern-web' },
            { label: 'Routing, P2P & Dial-In', slug: 'guides/routing-and-bridging' },
            { label: 'NetBoot & Time Server', slug: 'guides/netboot-and-time' },
            { label: 'WebAssembly Embed', slug: 'guides/webassembly' },
          ],
        },
        {
          label: 'Reference & Automation',
          items: [
            { label: 'CLI Reference (aft)', slug: 'reference/cli' },
            { label: 'MCP Server (AI Agents)', slug: 'reference/mcp' },
            { label: 'Architecture & Protocols', slug: 'reference/architecture' },
            { label: 'Troubleshooting & Software', slug: 'reference/troubleshooting' },
          ],
        },
        {
          label: 'Project Links',
          items: [
            {
              label: 'Live Test Matrix',
              link: '/test-matrix/',
            },
            {
              label: 'LLM Index (llms.txt)',
              link: 'https://codebutler.github.io/AfterTalk/llms.txt',
            },
            {
              label: 'Full LLM Docs (llms-full.txt)',
              link: 'https://codebutler.github.io/AfterTalk/llms-full.txt',
            },
            {
              label: 'GitHub Releases',
              link: 'https://github.com/codebutler/AfterTalk/releases',
            },
          ],
        },
      ],
    }),
  ],
});
