import { sidebar } from './src/navigation.mjs';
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
      sidebar,
    }),
  ],
});
