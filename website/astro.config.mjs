import { readFileSync } from 'node:fs';
import { sidebar } from './src/navigation.mjs';
import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';

// Expressive Code paints its Copy button glyph as a CSS mask, so it needs a data URL.
const copyIcon = `url("data:image/svg+xml,${encodeURIComponent(
  readFileSync(new URL('./src/assets/icons/copy.svg', import.meta.url), 'utf8')
    .replaceAll('currentColor', 'black')
    .trim(),
)}")`;

export default defineConfig({
  site: 'https://codebutler.github.io',
  base: '/AfterTalk/',
  trailingSlash: 'ignore',
  integrations: [
    starlight({
      title: 'AfterTalk',
      favicon: '/mac.svg',
      head: [
        {
          tag: 'script',
          attrs: {
            src: 'https://cdn.telemetrydeck.com/websdk/telemetrydeck.min.js',
            'data-app-id': '857FBB68-712A-45A8-8E16-832D1D81ADC8',
            defer: true,
          },
        },
      ],
      customCss: ['./src/docs.css'],
      components: {
        Head: './src/components/Head.astro',
        Header: './src/components/DocsHeader.astro',
        MobileMenuFooter: './src/components/MenuLinks.astro',
        ThemeProvider: './src/components/ThemeProvider.astro',
        ThemeSelect: './src/components/ThemeSelect.astro',
      },
      expressiveCode: {
        // Every example gets a window title bar. docs.css draws it as a Platinum window.
        defaultProps: { frame: 'terminal' },
        styleOverrides: {
          borderRadius: '0',
          borderWidth: '1px',
          borderColor: 'var(--frame)',
          codeBackground: 'var(--well)',
          uiFontFamily: 'Inter, sans-serif',
          frames: {
            frameBoxShadowCssValue: 'none',
            editorBackground: 'var(--well)',
            terminalBackground: 'var(--well)',
            terminalTitlebarBackground: 'var(--plat)',
            terminalTitlebarForeground: 'var(--plat-ink)',
            terminalTitlebarBorderBottomColor: 'var(--frame)',
            terminalTitlebarDotsOpacity: '0',
            inlineButtonForeground: 'var(--plat-ink)',
            tooltipSuccessBackground: 'var(--plat)',
            tooltipSuccessForeground: 'var(--plat-ink)',
            copyIcon,
          },
        },
      },
      sidebar,
    }),
  ],
});
