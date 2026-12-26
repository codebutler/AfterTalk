import { load } from 'cheerio';
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import assert from 'node:assert/strict';

const base = new URL('https://codebutler.github.io/AfterTalk/');
const files = readdirSync('dist', { recursive: true });
const pages = new Map(
  files
    .filter((f) => f.endsWith('.html'))
    .map((file) => [file, load(readFileSync(join('dist', file), 'utf8'))]),
);
const errors = [];
let count = 0;
for (const [file, $] of pages) {
  for (const node of $('[href], [src]')) {
    const ref = node.attribs.href ?? node.attribs.src;
    const url = new URL(ref, new URL(file, base));
    if (url.origin !== base.origin) continue;
    count++;
    const path = decodeURIComponent(url.pathname.slice(base.pathname.length));
    const target = path.endsWith('/') || !path ? path + 'index.html' : path;
    const id = decodeURIComponent(url.hash.slice(1));
    if (
      !url.pathname.startsWith(base.pathname) ||
      !existsSync(join('dist', target)) ||
      (id &&
        pages.has(target) &&
        !pages
          .get(target)('[id]')
          .toArray()
          .some((e) => e.attribs.id === id))
    ) {
      errors.push(`${file}: ${ref}`);
    }
  }
  for (const img of $('img[src*="/gui/light/"]')) {
    const dark = img.attribs.src.replace('/light/', '/dark/');
    if (
      !$('img')
        .toArray()
        .some((i) => i.attribs.src === dark)
    )
      errors.push(`${file}: missing ${dark}`);
  }
}
assert.deepEqual(errors, []);
for (const file of ['llms.txt', 'llms-full.txt', 'test-matrix/index.html']) {
  assert(statSync(join('dist', file)).size > 0);
}
const full = readFileSync('dist/llms-full.txt', 'utf8');
for (const page of pages.keys()) {
  if (page.startsWith('docs/')) assert(full.includes(new URL('.', new URL(page, base)).href));
}
console.log(
  `Checked ${pages.size} HTML pages and ${count} local references. No broken links or images.`,
);
