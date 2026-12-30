import { createRequire } from 'node:module';
import { startStaticServer } from '../smoke-test.mjs';
const { chromium } = createRequire(import.meta.url)('playwright');
const srv = await startStaticServer(process.argv[2]);
const browser = await chromium.launch({ channel: 'chromium', args: ['--no-sandbox'] });
const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
page.on('pageerror', (e) => console.log('PAGEERROR', String(e)));
await page.goto(srv.demoUrl);
await page.waitForFunction(() => window.afterTalkDemo?.isReady, null, { timeout: 60000 });
const ids = await page.evaluate(() => window.afterTalkDemo.manifest.machines.filter((m) => m.emulator !== 'snow').map((m) => m.id));
for (const id of ids) await page.evaluate((i) => { window.afterTalkDemo.launchMachine(i); }, id).catch((e) => console.log('launch', id, String(e)));
for (let t = 0; t < 14; t++) {
  await page.waitForTimeout(10000);
  await page.evaluate(() => window.afterTalkDemo.triggerNBPRefresh());
  const s = await page.evaluate((all) => { const a = window.afterTalkDemo, st = a.getSwitchSnapshot().stats; return { map: a.getAfterTalkStatus().networkMap.nodeTitles, m: all.map((i) => [i, a.getMachine(i)?.state, st.perPortTx[i], st.perPortRx[i]]) }; }, ids);
  console.log('MACS', JSON.stringify(s));
}
console.log((await page.screenshot({ type: 'jpeg', quality: 45 })).toString('base64').replace(/(.{1000})/g, 'IMG $1\n').replace(/\n([^I][^\n]*)$/, '\nIMG $1'));
process.exit(0);
