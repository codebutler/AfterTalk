import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';

export default defineConfig({
  site: 'https://codebutler.github.io',
  base: '/AfterTalk/',
  trailingSlash: 'ignore',
  integrations: [
    starlight({
      title: 'AfterTalk',
      favicon: '/mac.svg',
      customCss: ['./src/docs.css'],
      components: {
        Head: './src/components/Head.astro',
        Header: './src/components/DocsHeader.astro',
        MobileMenuFooter: './src/components/MenuLinks.astro',
      },
      sidebar: [
        { label: 'Getting started', items: ['docs/start', 'docs/file-sharing', 'docs/mounts'] },
        {
          label: 'Classic Mac services',
          items: [
            'docs/printing',
            'docs/remote',
            'docs/linking',
            'docs/web',
            'docs/netboot',
            'docs/time',
          ],
        },
        { label: 'Networking', items: ['docs/routing', 'docs/peers', 'docs/dial-in'] },
        { label: 'Developer tools', items: ['docs/cli', 'docs/mcp', 'docs/embed'] },
      ],
    }),
  ],
});
