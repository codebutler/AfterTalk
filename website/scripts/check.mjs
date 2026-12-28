import assert from 'node:assert/strict';
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { fromHtml } from 'hast-util-from-html';
import { visit } from 'unist-util-visit';
import { DEFAULT_BASE, getSiteBase } from './site-base.mjs';

const base = new URL(getSiteBase(), 'https://codebutler.github.io');
const requireDemo = process.env.AFTERTALK_REQUIRE_DEMO === '1';
const hasStagedDemo = existsSync(join('dist', 'demo', 'index.html'));
const files = readdirSync('dist', { recursive: true });
const pages = new Map();
const errors = [];
let count = 0;

// Collect fragment targets before checking cross-page links.
for (const file of files.filter((file) => file.endsWith('.html'))) {
  const html = readFileSync(join('dist', file), 'utf8');
  assert(!html.includes('AfterTalk' + 'GUI'), file);
  const ids = new Set();
  const refs = [];
  const images = new Set();
  visit(fromHtml(html), 'element', ({ tagName, properties: { id, href, src } }) => {
    if (id) ids.add(id);
    if (href) refs.push(href);
    if (src) refs.push(src);
    if (tagName === 'img' && src) images.add(src);
  });
  for (const image of images) {
    for (const theme of ['light', 'dark']) {
      const prefix = base.pathname + 'gui/' + theme + '/';
      if (!image.startsWith(prefix)) continue;
      const other = theme === 'light' ? 'dark' : 'light';
      const pair = image.replace(prefix, base.pathname + 'gui/' + other + '/');
      if (!images.has(pair)) errors.push(`${file}: missing ${pair}`);
    }
  }
  pages.set(file, { ids, refs });
}

for (const [file, { refs }] of pages) {
  for (const ref of refs) {
    const url = new URL(ref, new URL(file, base));
    if (
      url.origin === 'https://github.com' &&
      ['blob', 'tree'].some((kind) =>
        url.pathname.startsWith('/codebutler/AfterTalk/' + kind + '/main/'),
      )
    ) {
      const source = decodeURIComponent(url.pathname.split('/main/')[1]);
      assert(existsSync(join('..', source)), source);
    }
    if (url.origin !== base.origin) continue;
    count++;
    const path = decodeURIComponent(url.pathname.slice(base.pathname.length));
    const target = path.endsWith('/') || !path ? path + 'index.html' : path;
    const id = decodeURIComponent(url.hash.slice(1));
    if (target === 'demo/index.html' && !hasStagedDemo && !requireDemo) {
      continue;
    }
    if (
      !url.pathname.startsWith(base.pathname) ||
      !existsSync(join('dist', target)) ||
      (id && pages.has(target) && !pages.get(target).ids.has(id))
    ) {
      errors.push(`${file}: ${ref}`);
    }
  }
}
assert.deepEqual(errors, []);
const requiredFiles = [
  'index.html',
  'docs/start/index.html',
  'install.sh',
  'llms.txt',
  'llms-full.txt',
  'test-matrix/index.html',
];
if (requireDemo || hasStagedDemo) {
  requiredFiles.push(
    'demo/index.html',
    'demo/boot.js',
    'demo/sw.js',
    'demo/machines.json',
    'demo/AfterTalkGUI.wasm',
  );
}
for (const file of requiredFiles) {
  assert(statSync(join('dist', file)).size > 0, `Missing or empty ${file}`);
}
const index = readFileSync('dist/llms.txt', 'utf8');
const full = readFileSync('dist/llms-full.txt', 'utf8');
assert(full.startsWith(index));
assert(!full.includes('AfterTalk' + 'GUI'));
assert(!full.includes('](' + DEFAULT_BASE));
assert(!full.includes('](' + base.pathname));
if (base.pathname !== DEFAULT_BASE) {
  const defaultOriginUrl = new URL(DEFAULT_BASE, base.origin).href;
  const canonicalInstallerUrl = `${defaultOriginUrl}install.sh`;
  for (const line of full.split('\n')) {
    let idx = line.indexOf(defaultOriginUrl);
    while (idx !== -1) {
      const candidate = line.slice(idx);
      assert(
        candidate.startsWith(base.href) || candidate.startsWith(canonicalInstallerUrl),
        `Expected preview URL under ${base.href}, found: ${candidate.slice(0, 80)}`,
      );
      idx = line.indexOf(defaultOriginUrl, idx + 1);
    }
  }
}
for (const page of pages.keys()) {
  if (!page.startsWith('docs/') || page === 'docs/web/index.html') continue;
  const url = new URL('.', new URL(page, base)).href;
  assert(index.includes('](' + url + ')'), url);
  assert(full.includes('\n' + url + '\n'), url);
}
console.log(
  `Checked ${pages.size} HTML pages and ${count} local references (base: ${base.pathname}). No broken links or images.`,
);
