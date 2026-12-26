import { getCollection } from 'astro:content';
import { readFile } from 'node:fs/promises';
import type { APIRoute } from 'astro';

export function getStaticPaths() {
  return ['llms.txt', 'llms-full.txt'].map((file) => ({ params: { file } }));
}

export const GET: APIRoute = async ({ params, site }) => {
  const base = new URL(import.meta.env.BASE_URL, site);
  const guides = (await getCollection('docs', (e) => !e.data.draft)).sort((a, b) =>
    a.id.localeCompare(b.id),
  );
  const intro =
    '# AfterTalk\n\n> AppleTalk and AppleShare for macOS and Linux. Connect to Macs running System 7 through Mac OS 9.';
  const index = guides.map(
    ({ id, data }) => `- [${data.title}](${base}${id}/): ${data.description}`,
  );
  const reference = 'https://github.com/codebutler/AfterTalk/blob/main/Documentation/REFERENCE.md';
  const sections = [
    intro,
    '## Guides',
    index.join('\n'),
    '## Reference',
    `- [CLI and protocols](${reference})\n- [Test matrix](${base}test-matrix/)\n- [Complete text](${base}llms-full.txt)`,
  ];
  if (params.file === 'llms-full.txt') {
    for (const { id, data, body } of guides) {
      sections.push(`# ${data.title}\n\n${base}${id}/\n\n${body}`);
    }
    sections.push(reference, await readFile('../Documentation/REFERENCE.md', 'utf8'));
  }
  return new Response(sections.join('\n\n') + '\n');
};
