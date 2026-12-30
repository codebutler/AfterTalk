import { createRequire } from 'node:module';
import { startStaticServer } from '../smoke-test.mjs';
const { chromium } = createRequire(import.meta.url)('playwright');
const [dist, minutes, watchMs] = [process.argv[2], Number(process.argv[3]), Number(process.argv[4])];
const srv = await startStaticServer(dist);
const browser = await chromium.launch({ channel: 'chromium', args: ['--no-sandbox'] });
let boots = 0, crashes = 0;
const end = Date.now() + minutes * 60e3;
while (Date.now() < end) {
  const page = await (await browser.newContext({ viewport: { width: 1440, height: 900 } })).newPage();
  let crash = null; const t0 = Date.now();
  page.on('pageerror', (e) => { crash ??= { at: Date.now() - t0, stack: String(e.stack || e) }; });
  await page.addInitScript(() => {
    const W = window.Worker; const lab = (window.__lab = { tx: [], sab: null, ctl: null });
    const hex = (f) => [...f.slice(0, 96)].map((b) => b.toString(16).padStart(2, '0')).join('');
    window.__labDump = () => {
      if (!lab.sab) return null;
      const m = new Int32Array(lab.sab, 0, 2), b = new Uint8Array(lab.sab), rx = [];
      for (let i = 1; i <= 32; i++) { const o = 8 + ((m[0] + i - 1) % 32) * 1516; const n = b[o] | (b[o + 1] << 8); if (n) rx.push(n + ':' + hex(b.slice(o + 2, o + 2 + n))); }
      return { head: m[0], tail: m[1], rx, tx: lab.tx.slice(-25), txCount: lab.n, ctl: [...new Int32Array(lab.ctl)].join(',') };
    };
    lab.n = 0;
    window.Worker = class extends W {
      constructor(u, o) { super(u, o); if (String(u).includes('basilisk-worker')) this.addEventListener('message', (e) => { if (e.data?.type === 'net-send') { lab.n++; lab.tx.push(Math.round(performance.now()) + ':' + e.data.frame.length + ':' + hex(e.data.frame)); if (lab.tx.length > 60) lab.tx.shift(); } else if (e.data?.type !== 'disk-activity') lab.tx.push(Math.round(performance.now()) + ':MSG ' + e.data?.type); }); }
      postMessage(m, t) { if (m?.etherSAB) { lab.sab = m.etherSAB; lab.ctl = m.controlSAB; } return super.postMessage(m, t); }
    };
  });
  try {
    await page.goto(srv.demoUrl, { waitUntil: 'domcontentloaded' });
    while (Date.now() - t0 < watchMs && !crash) await page.waitForTimeout(200);
    boots++;
    const s = await page.evaluate(() => ({ dump: window.__labDump(), sw: window.afterTalkDemo?.getSwitchSnapshot?.()?.stats, dev: window.afterTalkDemo?.getAfterTalkStatus?.()?.networkMap?.deviceCount }));
    if (crash) { crashes++; console.log('CRASH', JSON.stringify({ ...crash, ...s })); await page.screenshot({ path: '/tmp/crash.png' }); }
    else console.log('OK', JSON.stringify({ dev: s.dev, tx: s.dump?.txCount, rx: s.sw?.perPortRx, total: s.sw?.totalFrames }));
    if (boots === 1) console.log('SAMPLE', JSON.stringify(s.dump));
  } catch (e) { console.log('ERR', String(e).slice(0, 200)); }
  await page.context().close();
}
console.log(`SUMMARY boots=${boots} crashes=${crashes}`);
process.exit(0);
