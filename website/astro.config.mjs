import { readFileSync } from 'node:fs';
import { sidebar } from './src/navigation.mjs';
import { defineConfig } from 'astro/config';
import { unified } from '@astrojs/markdown-remark';
import starlight from '@astrojs/starlight';
import { visit } from 'unist-util-visit';
import { DEFAULT_BASE, getSiteBase, rewriteSiteBaseUrl } from './scripts/site-base.mjs';

const siteBase = getSiteBase();

function remarkRewriteSiteBase() {
  return (tree) => {
    if (siteBase === DEFAULT_BASE) return;
    visit(tree, (node) => {
      if (node.type === 'link' || node.type === 'image' || node.type === 'definition') {
        node.url = rewriteSiteBaseUrl(node.url, siteBase);
      }
    });
  };
}

function rehypeRewriteSiteBase() {
  return (tree) => {
    if (siteBase === DEFAULT_BASE) return;
    visit(tree, 'element', (node) => {
      const props = node.properties;
      if (!props) return;
      for (const attr of ['href', 'src', 'poster']) {
        if (typeof props[attr] === 'string') {
          props[attr] = rewriteSiteBaseUrl(props[attr], siteBase);
        }
      }
    });
  };
}

// Expressive Code paints its Copy button glyph as a CSS mask, so it needs a data URL.
const copyIcon = `url("data:image/svg+xml,${encodeURIComponent(
  readFileSync(new URL('./src/assets/icons/copy.svg', import.meta.url), 'utf8')
    .replaceAll('currentColor', 'black')
    .trim(),
)}")`;

export default defineConfig({
  site: 'https://codebutler.github.io',
  base: siteBase,
  trailingSlash: 'ignore',
  markdown: {
    processor: unified({
      remarkPlugins: [remarkRewriteSiteBase],
      rehypePlugins: [rehypeRewriteSiteBase],
    }),
  },
  integrations: [
    starlight({
      title: 'AfterTalk',
      favicon: '/favicon.svg',
      head: [
        {
          tag: 'link',
          attrs: {
            rel: 'apple-touch-icon',
            sizes: '180x180',
            href: `${siteBase}apple-touch-icon.png`,
          },
        },
        {
          tag: 'script',
          attrs: {
            // Vendored TelemetryDeck WebSDK, served first-party (see public/vendor/). A third-party
            // analytics script must not share this origin with the browser admin console, whose
            // stored keys any same-origin script can read.
            src: `${siteBase}vendor/telemetrydeck.min.js`,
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
