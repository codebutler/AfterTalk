import { createRequire } from 'node:module';
import path from 'node:path';
import { startStaticServer } from '../smoke-test.mjs';
const { chromium } = createRequire(import.meta.url)('playwright');
const [perSec, gate, minutes] = [Number(process.argv[2]), process.argv[3] === 'gate', Number(process.argv[4])];
const srv = await startStaticServer(path.resolve('scripts/wasm/demo'));
const base = `http://127.0.0.1:${srv.port}/`;
const browser = await chromium.launch({ channel: 'chromium', args: ['--no-sandbox'] });
const results = [];
const end = Date.now() + minutes * 60e3;
await Promise.all([0, 1].map(async (w) => {
  const page = await browser.newPage();
  page.on('pageerror', (e) => page.evaluate((s) => { window.__crash = s; }, String(e.stack || e)).catch(() => {}));
  page.on('console', (m) => { if (m.type() === 'error') console.log('console', m.text().slice(0, 200)); });
  await page.goto(new URL('crashlab/index.html', base).href);
  await page.waitForFunction(() => window.ready);
  console.log('loaded', await page.evaluate(() => window.load()));
  while (Date.now() < end) {
    const r = await page.evaluate((o) => window.bootOnce(o), { perSec, gate, maxMs: 45000, settleMs: 5000 });
    results.push(r); console.log('BOOT', JSON.stringify(r));
  }
}));
console.log(`SUMMARY perSec=${perSec} gate=${gate} boots=${results.length} crashes=${results.filter((r) => r.crash).length} neverSent=${results.filter((r) => !r.crash && r.firstTx === null).length}`);
await browser.close(); process.exit(0);
