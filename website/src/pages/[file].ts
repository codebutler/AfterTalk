import { getCollection } from 'astro:content';
import type { APIRoute } from 'astro';
import { fromHtml } from 'hast-util-from-html';
import { unified } from 'unified';
import parse from 'remark-parse';
import stringify from 'remark-stringify';
import gfm from 'remark-gfm';
import { visit } from 'unist-util-visit';
import { sidebar } from '../navigation.mjs';
import { renderHostMarkdownTable, renderVintageMarkdownTable } from '../data/compatibility';
import { rewriteSiteBaseUrl } from '../../scripts/site-base.mjs';

export function getStaticPaths() {
  return ['llms.txt', 'llms-full.txt'].map((file) => ({ params: { file } }));
}

function extractText(node: { type: string; value?: string; children?: unknown[] }): string {
  if (node.type === 'text') return node.value ?? '';
  if (!Array.isArray(node.children)) return '';
  return node.children
    .map((child) => extractText(child as { type: string; value?: string; children?: unknown[] }))
    .join('');
}

function parseSingleTag(line: string) {
  const fragment = fromHtml(line, { fragment: true });
  const first = fragment.children.find((child) => child.type === 'element');
  return first?.type === 'element' ? first : null;
}

// Expand MDX components and disclosure tags to plain GFM for offline/LLM text readers.
function expandMdx(body: string, id: string): string {
  if (id !== 'docs/compatibility' && id !== 'docs/install') return body;
  const out: string[] = [];
  let inFence = false;
  for (const line of body.split('\n')) {
    const trimmed = line.trim();
    if (trimmed.startsWith('```')) {
      inFence = !inFence;
      out.push(line);
      continue;
    }
    if (inFence) {
      out.push(line);
      continue;
    }
    if (trimmed.startsWith('import ')) continue;
    if (trimmed === '<CompatibilityMatrix section="vintage" />') {
      out.push(renderVintageMarkdownTable());
      continue;
    }
    if (trimmed === '<CompatibilityMatrix section="hosts" />') {
      out.push(renderHostMarkdownTable());
      continue;
    }
    if (
      trimmed === '<Tabs>' ||
      trimmed === '</Tabs>' ||
      trimmed === '</TabItem>' ||
      trimmed === '</details>'
    ) {
      continue;
    }
    if (trimmed.startsWith('<details')) continue;
    if (trimmed.startsWith('<TabItem ')) {
      const el = parseSingleTag(trimmed);
      const label = typeof el?.properties?.label === 'string' ? el.properties.label : '';
      if (label) out.push(`### ${label}`);
      continue;
    }
    if (trimmed.startsWith('<summary>') && trimmed.endsWith('</summary>')) {
      const el = parseSingleTag(trimmed);
      const title = el ? extractText(el).trim() : '';
      if (title) out.push(`### ${title}`);
      continue;
    }
    out.push(line);
  }
  return out.join('\n').trim();
}

// Resolve guide links for offline readers without rewriting URLs inside code examples.
const markdown = unified().use(parse).use(gfm).use(stringify, { bullet: '-' });
function guideText(body: string, url: URL, id: string, basePath: string) {
  const tree = markdown.parse(expandMdx(body, id));
  visit(tree, (node) => {
    if (node.type === 'link' || node.type === 'image' || node.type === 'definition') {
      node.url = new URL(rewriteSiteBaseUrl(node.url, basePath), url).href;
    }
  });
  return markdown.stringify(tree).trim();
}

export const GET: APIRoute = async ({ params, site }) => {
  const basePath = import.meta.env.BASE_URL;
  const base = new URL(basePath, site);
  const guides = new Map((await getCollection('docs', (e) => !e.data.draft)).map((e) => [e.id, e]));
  const sections = [
    '# AfterTalk',
    '> Everything you need to connect vintage Macs with the modern world. File sharing, printing, web browsing, remote screen control, and more. Link AppleTalk networks with friends over the internet. Automate with AI agents and AppleScript.',
  ];
  const chapters = [];
  for (const { label, items } of sidebar) {
    const links = [];
    for (const id of items) {
      const guide = guides.get(id);
      if (!guide?.body) throw new Error(`Missing guide: ${id}`);
      const url = new URL(id + '/', base);
      links.push(`- [${guide.data.title}](${url}): ${guide.data.description}`);
      if (params.file === 'llms-full.txt') {
        chapters.push(
          `# ${guide.data.title}\n\n${url}\n\n${guideText(guide.body, url, id, basePath)}`,
        );
      }
    }
    sections.push('## ' + label, links.join('\n'));
  }
  sections.push(
    '## Reference',
    `- [CLI and protocols](https://github.com/codebutler/AfterTalk/blob/main/docs/REFERENCE.md)\n- [Test matrix](${base}test-matrix/)\n- [Complete guide text](${base}llms-full.txt)`,
  );
  return new Response([...sections, ...chapters].join('\n\n') + '\n');
};
