import { createRequire } from 'node:module';
import path from 'node:path';
import { Worker } from 'node:worker_threads';
import { startStaticServer } from '../smoke-test.mjs';
const { chromium } = createRequire(import.meta.url)('playwright');
const [perSec, burn, minutes] = process.argv.slice(2).map(Number);
const srv = await startStaticServer(path.resolve('scripts/wasm/demo'));
const base = `http://127.0.0.1:${srv.port}/`;
for (let i = 0; i < burn; i++) new Worker('for(;;);', { eval: true });
const browser = await chromium.launch({ channel: 'chromium', args: ['--no-sandbox'] });
const results = [];
const end = Date.now() + minutes * 60e3;
while (Date.now() < end) {
  // A fresh context per boot, so the engine is compiled from scratch as on a first visit.
  const ctx = await browser.newContext(); const page = await ctx.newPage();
  page.on('pageerror', (e) => page.evaluate((s) => { window.__crash = s; }, String(e.stack || e)).catch(() => {}));
  await page.goto(new URL('crashlab/index.html', base).href);
  await page.waitForFunction(() => window.ready);
  await page.evaluate(() => window.load());
  const r = await page.evaluate((o) => window.bootOnce(o), { perSec, gate: false, maxMs: 30000, settleMs: 1000 });
  results.push(r); console.log('BOOT', JSON.stringify({ ...r, txKinds: undefined }));
  await ctx.close();
}
console.log(`SUMMARY perSec=${perSec} burn=${burn} boots=${results.length} crashes=${results.filter((r) => r.crash).length}`);
process.exit(0);
