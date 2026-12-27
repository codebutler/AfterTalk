import { getCollection } from 'astro:content';
import type { APIRoute } from 'astro';
import { unified } from 'unified';
import parse from 'remark-parse';
import stringify from 'remark-stringify';
import gfm from 'remark-gfm';
import { visit } from 'unist-util-visit';
import { sidebar } from '../navigation.mjs';

export function getStaticPaths() {
  return ['llms.txt', 'llms-full.txt'].map((file) => ({ params: { file } }));
}

// Resolve guide links for offline readers without rewriting URLs inside code examples.
const markdown = unified().use(parse).use(gfm).use(stringify, { bullet: '-' });
function guideText(body: string, url: URL) {
  const tree = markdown.parse(body);
  visit(tree, (node) => {
    if (node.type === 'link' || node.type === 'image' || node.type === 'definition') {
      node.url = new URL(node.url, url).href;
    }
  });
  return markdown.stringify(tree).trim();
}

export const GET: APIRoute = async ({ params, site }) => {
  const base = new URL(import.meta.env.BASE_URL, site);
  const guides = new Map((await getCollection('docs', (e) => !e.data.draft)).map((e) => [e.id, e]));
  const sections = [
    '# AfterTalk',
    '> Everything you need to connect vintage Macs with the modern world. Transfer files, share printers, browse the modern web with the built-in retro proxy, control screens remotely, and link AppleTalk networks with friends over the internet.',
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
        chapters.push(`# ${guide.data.title}\n\n${url}\n\n${guideText(guide.body, url)}`);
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
