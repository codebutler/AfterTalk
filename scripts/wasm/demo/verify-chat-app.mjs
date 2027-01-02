#!/usr/bin/env node
// verify-chat-app.mjs
// Starts each Mac of the built demo in headless Chromium, opens AfterTalk Chat from its desktop as a visitor
// would, joins the room that AfterTalk has open in the same page and writes a message there.
//
// Usage:
//   node scripts/wasm/demo/verify-chat-app.mjs <demo-dir> <pictures-dir> [--print-screenshots]

import fs from 'node:fs';
import path from 'node:path';
import { attachErrorTrackers, launchHeadlessChrome, openTab, sleep, startIsolatedServer } from './verify-harness.mjs';

const MENU_BAR_ROWS = 20; // Its clock changes all the time.
const BOOT_MS = 300_000;

const args = process.argv.slice(2).filter((arg) => !arg.startsWith('--'));
const printsPictures = process.argv.includes('--print-screenshots');
const demoDir = path.resolve(args[0] || '.build-wasm-demo/dist');
const shotsDir = path.resolve(args[1] || '/tmp/aftertalk-demo-chat');
fs.mkdirSync(shotsDir, { recursive: true });

async function until(what, check, timeoutMs, everyMs = 1000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const result = await check();
    if (result) return result;
    await sleep(everyMs);
  }
  throw new Error(`Timed out waiting for ${what}`);
}

/** One Mac of the page, used through its mouse and keyboard. */
class DemoMac {
  constructor(cdp, spec) {
    this.cdp = cdp;
    this.spec = spec;
    this.canvas = `document.querySelector('[data-machine-id="${spec.id}"] .machine-canvas')`;
    this.api = `window.afterTalkDemo.getMachine(${JSON.stringify(spec.id)})`;
  }

  async picture(name) {
    const data = await this.cdp.eval(`${this.canvas}.toDataURL('image/png').split(',')[1]`);
    const file = `${this.spec.id}-${name}.png`;
    fs.writeFileSync(path.join(shotsDir, file), Buffer.from(data, 'base64'));
    if (printsPictures) console.log(`@@SHOT ${file} ${data}`);
  }

  /** The screen below the menu bar as a number, to see whether it changed. */
  look() {
    return this.cdp.eval(`(() => {
      const c = ${this.canvas};
      const { data } = c.getContext('2d').getImageData(0, ${MENU_BAR_ROWS}, c.width, c.height - ${MENU_BAR_ROWS});
      let hash = 0;
      for (let i = 0; i < data.length; i += 4) hash = (Math.imul(hash, 31) + data[i] + data[i + 1] + data[i + 2]) | 0;
      return hash;
    })()`);
  }

  /** Waits until nothing has moved on the screen for a while. */
  async settle(what, stillMs, timeoutMs) {
    let last = null;
    let since = Date.now();
    await until(what, async () => {
      const state = await this.cdp.eval(`({ state: ${this.api}?.state, error: ${this.api}?.error })`);
      if (state.error) throw new Error(`${this.spec.name}: ${state.error}`);
      const now = state.state === 'running' ? await this.look() : null;
      if (now === null || now !== last) {
        last = now;
        since = Date.now();
        return false;
      }
      return Date.now() - since >= stillMs;
    }, timeoutMs);
  }

  /** Opens what lies there. Not with a double click: a slow computer can lose its second half. */
  async open(x, y) {
    await this.cdp.eval(`(async () => {
      const mac = ${this.api};
      const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
      mac.sendMouseMove(${x}, ${y});
      await wait(500);
      mac.sendMouseButton(true, ${x}, ${y});
      await wait(150);
      mac.sendMouseButton(false, ${x}, ${y});
      await wait(1500);
      mac.sendKey('MetaLeft', true);
      await wait(150);
      mac.sendKey('KeyO', true);
      await wait(150);
      mac.sendKey('KeyO', false);
      await wait(150);
      mac.sendKey('MetaLeft', false);
    })()`);
  }

  /** Types small letters and spaces. */
  async type(text) {
    for (const letter of text) await this.press(letter === ' ' ? 'Space' : `Key${letter.toUpperCase()}`);
  }

  async press(code) {
    await this.cdp.eval(`${this.api}.sendKey('${code}', true)`);
    await sleep(70);
    await this.cdp.eval(`${this.api}.sendKey('${code}', false)`);
    await sleep(70);
  }
}

/** The page's chat room: whether it is open, who is in it and how many messages they wrote. */
function chatRoom(cdp) {
  return cdp.eval(`(({ chatRoomRunning, chatRoomPeople, chatRoomMessages }) => ({
    isOpen: chatRoomRunning, people: chatRoomPeople, messages: chatRoomMessages,
  }))(window.afterTalkDemo.getAfterTalkStatus())`);
}

async function click(cdp, x, y) {
  for (const type of ['mouseMoved', 'mousePressed', 'mouseReleased']) {
    await cdp.send('Input.dispatchMouseEvent', { type, x, y, button: 'left', clickCount: 1 });
    await sleep(150);
  }
  await sleep(800);
}

async function chatFrom(cdp, spec, nickname) {
  await cdp.eval(`window.afterTalkDemo.launchMachine(${JSON.stringify(spec.id)}).then(() => true)`);
  const mac = new DemoMac(cdp, spec);
  try {
    await mac.settle(`${spec.name} to start`, 12_000, BOOT_MS);
    await mac.picture('desktop');
    if (!await cdp.eval(`${mac.api}.hasDiskChanges`)) throw new Error('Its disk has no programs of ours');
    // scripts/wasm/preinstall_chat.py sets the corner of the icon. Up to System 7 the Finder counts from below
    // the menu bar, so this is the lower part of the icon on some Macs and the upper one on others.
    await mac.open(spec.screenWidth - 64 + 16, Math.floor(spec.screenHeight / 2) - 48 + 26);
    await sleep(25_000); // The room's name comes a few seconds after the window
    await mac.picture('rooms');
    await mac.type(nickname);
    await mac.press('Enter');
    await until(`${nickname} to join the room`, async () => (await chatRoom(cdp)).people.includes(nickname), 60_000);
    await sleep(3000);
    const { messages } = await chatRoom(cdp);
    await mac.type(`hello from ${nickname}`);
    await mac.press('Enter');
    await until(`what ${nickname} wrote`, async () => (await chatRoom(cdp)).messages > messages, 30_000);
    await sleep(3000);
  } catch (err) {
    if (spec.emulator === 'snow') { // TEMPORARY: where did the Finder put it?
      await mac.picture('failed');
      await mac.open(472, 50);
      await sleep(8000);
    }
    throw err;
  } finally {
    await mac.picture('end').catch((err) => console.log(`No picture: ${err.message}`));
    await cdp.eval(`window.afterTalkDemo.stopMachine(${JSON.stringify(spec.id)}).then(() => true)`);
  }
  console.log(`${spec.name}: ${nickname} opened AfterTalk Chat from the desktop and wrote in the room`);
}

async function main() {
  const { server, port } = await startIsolatedServer(demoDir);
  const { chrome, cdpPort } = await launchHeadlessChrome({
    userDataDir: fs.mkdtempSync('/tmp/aftertalk-demo-chat-'),
    swiftshaderWebgl: true,
    backgroundThrottlingDisabled: true,
  });
  let failures = 0;
  try {
    const { cdp } = await openTab(cdpPort, `http://127.0.0.1:${port}/?noautoboot=1&wisp=off&nonostr=1`, { deviceScaleFactor: 1 });
    const { pageExceptions } = attachErrorTrackers(cdp);
    await until('the page', () => cdp.eval('Boolean(window.afterTalkDemo?.isReady && window.afterTalkDemo.getAfterTalkStatus()?.nodeAddress)'), 60_000);
    await until('the chat room to open', async () => (await chatRoom(cdp)).isOpen, 30_000);
    // Chat in the toolbar, then Open Chat Room: AfterTalk's own window shows what the Macs write.
    await click(cdp, 352, 64);
    await click(cdp, 380, 118);
    const machines = await cdp.eval('window.afterTalkDemo.manifest.machines');
    const names = ['ada', 'grace', 'alan', 'edsger'];
    for (const variant of ['A', 'C']) { // TEMPORARY
      const spec = machines[0];
      await cdp.eval(`window.afterTalkDemo.manifest.machines[0].assets.diskChanges = './disk-changes/${variant}.gz'`);
      await cdp.eval(`window.afterTalkDemo.launchMachine('${spec.id}').then(() => true)`);
      const mac = new DemoMac(cdp, spec);
      await mac.settle('System 6', 12_000, BOOT_MS).catch((err) => console.log(err.message));
      await mac.picture(`variant${variant}`);
      await cdp.eval(`window.afterTalkDemo.stopMachine('${spec.id}').then(() => true)`);
    }
    await cdp.eval(`window.afterTalkDemo.manifest.machines[0].assets.diskChanges = '${machines[0].assets.diskChanges}'`);
    for (const [index, spec] of machines.entries()) {
      try {
        await chatFrom(cdp, spec, names[index]);
      } catch (err) {
        failures += 1;
        console.log(`PROBLEM ${spec.name}: ${err.message}`);
      }
    }
    await cdp.screenshot(path.join(shotsDir, 'page.png'));
    if (printsPictures) console.log(`@@SHOT page.png ${fs.readFileSync(path.join(shotsDir, 'page.png')).toString('base64')}`);
    for (const text of pageExceptions) {
      failures += 1;
      console.log(`PROBLEM in the page: ${text}`);
    }
  } finally {
    chrome.kill();
    server.close();
  }
  process.exit(failures ? 1 : 0);
}

await main();
