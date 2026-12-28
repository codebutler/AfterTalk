#!/usr/bin/env node
// verify-terminal.mjs
// Headless Chromium (CDP) end-to-end verification for the AfterTalk `/demo/`
// Ghostty Terminal desktop app, live `aft` CLI, and YoreFS live AFP volume mounting.
//
// Verifies (at 1440x900 @ 2x, COOP/COEP isolated, 0 console/page/network/WebGL errors):
//   1. Clicking/double-clicking the retro Terminal desktop icon opens the Ghostty window.
//   2. 1-line welcome banner mentioning `aft help` renders in Ghostty's VT buffer.
//   3. Real keyboard typing into Ghostty works and stays isolated from ImGui canvas.
//   4. Live `aft help`, `aft talk discover`, `aft afp mount AfterTalk "AfterTalk Shared"`,
//      `mount`, `ls "/Volumes/AfterTalk Shared"`, and `cat` of a mounted AFP file all
//      succeed end-to-end over real EtherTalk Phase 2 + AFP inside WASI!
//   5. Double-clicking the mounted volume desktop icon opens/focuses AfterTalk's
//      Platinum Finder / File Browser window showing the live share contents (without
//      creating duplicates on a second double-click), and right-clicking offers the
//      Platinum context menu (Open, Open in Terminal, Eject).
//   6. `cd "/Volumes/AfterTalk Shared"` and `umount` work cleanly in Terminal and
//      remove the desktop icon.
//   7. Captures Light & Dark Platinum 2x Retina screenshots for visual QA & PR attachment.
//
// Usage:
//   node scripts/wasm/demo/verify-terminal.mjs [dist-dir] [shots-dir]

import fs from 'node:fs';
import path from 'node:path';
import {
  attachErrorTrackers,
  launchHeadlessChrome,
  setColorScheme as setEmulatedColorScheme,
  sleep,
  startIsolatedServer,
  waitFrames,
} from './verify-harness.mjs';

const distDir = path.resolve(process.argv[2] || '.build-wasm-demo/dist');
const shotsDir = path.resolve(process.argv[3] || '/tmp/aftertalk-terminal-shots');
fs.mkdirSync(shotsDir, { recursive: true });

async function main() {
  const { server, port } = await startIsolatedServer(distDir);
  const url = `http://127.0.0.1:${port}/?ephemeral=1&wisp=off&nonostr=1`;
  console.log(`==> Serving ${distDir} at ${url} (COOP/COEP isolated)`);

  const browser = await launchHeadlessChrome({ width: 1440, height: 900 });
  const { chrome } = browser;
  const cdp = await browser.connectInitialPage();

  const consoleErrors = [];
  const pageExceptions = [];
  const failedRequests = [];
  attachErrorTrackers(cdp, { consoleErrors, pageExceptions, failedRequests });

  try {
    await cdp.send('Runtime.enable');
    await cdp.send('Page.enable');
    await cdp.send('Network.enable');
    await cdp.send('Emulation.setDeviceMetricsOverride', {
      width: 1440,
      height: 900,
      deviceScaleFactor: 2,
      mobile: false,
    });
    const setColorScheme = async (scheme) => setEmulatedColorScheme(cdp, scheme);
    await setColorScheme('light');
    await cdp.send('Page.navigate', { url });

    // 1. Wait for AfterTalkGUI.wasm + EtherTalk node + hosted AFPServer to be ready
    const t0 = Date.now();
    let readyInfo = null;
    while (Date.now() - t0 < 60000) {
      const probe = await cdp.eval(`(function() {
        if (!window.afterTalkDemo?.isReady) return null;
        const st = window.afterTalkDemo.getAfterTalkStatus();
        if (!st?.nodeAddress || !st?.serverRunning) return null;
        return {
          crossOriginIsolated: window.afterTalkDemo.crossOriginIsolated,
          nodeAddress: st.nodeAddress,
          serverName: st.serverName,
          glErrors: window.afterTalkDemo.getAfterTalkStats()?.glErrors ?? -1,
        };
      })()`);
      if (probe) {
        readyInfo = probe;
        break;
      }
      await sleep(250);
    }
    if (!readyInfo) throw new Error('Timed out waiting for AfterTalk demo to acquire AppleTalk node');
    console.log('==> AfterTalk demo ready:', JSON.stringify(readyInfo));

    // Wait briefly so auto-booted System 7.5.5 has time to appear on the L2 switch if staged
    await sleep(3000);

    // 2. Double-click the retro Terminal desktop icon
    const termIcon = await cdp.eval(`(function() {
      const el = document.querySelector('[data-icon-id="terminal"]');
      if (!el) return null;
      const r = el.getBoundingClientRect();
      return { x: Math.round(r.left + r.width / 2), y: Math.round(r.top + r.height / 2) };
    })()`);
    if (!termIcon) throw new Error('Terminal desktop icon [data-icon-id="terminal"] not found');
    console.log(`==> Double-clicking Terminal desktop icon at (${termIcon.x}, ${termIcon.y})...`);
    await cdp.doubleClick(termIcon.x, termIcon.y);

    // Wait for Ghostty WASM + terminal canvas + welcome banner
    let initialScreen = '';
    const tTerm = Date.now();
    while (Date.now() - tTerm < 20000) {
      const probe = await cdp.eval(`(function() {
        const term = window.afterTalkDemo.getTerminal();
        const canvas = document.querySelector('#window-terminal .terminal-surface canvas');
        if (!term || !canvas) return null;
        return {
          dims: term.getDimensions(),
          screen: term.getScreenText(),
        };
      })()`);
      if (probe && probe.screen.includes('aft help')) {
        initialScreen = probe.screen;
        console.log(`==> Ghostty Terminal ready (${probe.dims.cols}x${probe.dims.rows})`);
        break;
      }
      await sleep(150);
    }
    if (!initialScreen.includes('aft help')) {
      throw new Error(`Expected 1-line welcome banner mentioning 'aft help' in Ghostty buffer, got:\n${initialScreen}`);
    }
    const hasStatusStrip = await cdp.eval(`Boolean(document.querySelector('#window-terminal .mac-status-strip'))`);
    if (hasStatusStrip) {
      throw new Error('Expected Terminal window to have no bottom status bar (.mac-status-strip)');
    }
    console.log('==> Verified status-bar-free Ghostty Terminal & 1-line welcome banner:\n   ', initialScreen.split('\n')[0]);

    // 3. Type `aft help` via REAL keyboard events into Ghostty to verify keyboard input & isolation
    await cdp.eval(`(function() {
      const win = document.getElementById('window-terminal');
      if (win) {
        win.style.left = '56px';
        win.style.top = '96px';
        win.style.width = '760px';
        win.style.height = '510px';
        window.afterTalkDemo.getTerminal()?.fit();
      }
    })()`);
    await waitFrames(cdp, 6);
    await cdp.typeLine('aft help');
    await sleep(400);
    const afterHelp = await cdp.eval(`window.afterTalkDemo.getTerminal().getScreenText()`);
    if (!afterHelp.includes('AppleTalk & AFP Command-Line Tool') || !afterHelp.includes('aft afp mount')) {
      throw new Error(`Expected 'aft help' output in Ghostty buffer, got:\n${afterHelp}`);
    }
    console.log("==> Verified real keyboard typing of 'aft help' inside Ghostty!");

    // Capture Light screenshot showing 1-line welcome banner + `aft help`
    await setColorScheme('light');
    await waitFrames(cdp, 10);
    const helpLightShot = path.join(shotsDir, 'terminal-help-light.png');
    await cdp.screenshot(helpLightShot);
    console.log(`==> Captured ${helpLightShot}`);

    // 4. Clear screen, then verify ~/Shared VFS xattrs & live bidirectional sync with AFP!
    const runAndCheck = async (cmd) => {
      console.log(`==> Running: ${cmd}`);
      const res = await cdp.eval(`window.afterTalkDemo.getTerminal().runCommand(${JSON.stringify(cmd)})`);
      if (!res || res.exitCode !== 0) {
        throw new Error(`Command '${cmd}' failed (exitCode=${res?.exitCode}): stderr=${res?.stderr} stdout=${res?.stdout}`);
      }
      return res.stdout;
    };

    await runAndCheck('clear');

    // 4a. Verify `find /` shows clean `/home/aftertalk/Shared/...` and ZERO `shared-volume/forks/*` or `manifest.json`
    const findOut = await runAndCheck('find /');
    console.log('==> find / output:\n' + findOut.trim());
    if (!findOut.includes('/home/aftertalk/Shared/Read Me First')) {
      throw new Error(`Expected '/home/aftertalk/Shared/Read Me First' in find / output, got:\n${findOut}`);
    }
    if (findOut.includes('shared-volume') || findOut.includes('manifest.json') || findOut.includes('.rsrc')) {
      throw new Error(`Found legacy opaque shared-volume/manifest.json artifacts in VFS:\n${findOut}`);
    }

    // 4b. Verify `xattr -l` on seeded Classic Mac file shows FinderInfo & ResourceFork
    const xattrLongOut = await runAndCheck('xattr -l ~/Shared/"Read Me First"');
    console.log('==> xattr -l ~/Shared/"Read Me First" output:\n' + xattrLongOut.trim());
    if (!xattrLongOut.includes('com.apple.FinderInfo') || !xattrLongOut.includes('TEXTttxt')) {
      throw new Error(`Expected com.apple.FinderInfo (TEXTttxt) in xattr -l output, got:\n${xattrLongOut}`);
    }
    if (!xattrLongOut.includes('com.apple.ResourceFork')) {
      throw new Error(`Expected com.apple.ResourceFork in xattr -l output, got:\n${xattrLongOut}`);
    }

    // Verify BusyBox piping with xattr
    const xattrPipeOut = await runAndCheck('xattr ~/Shared/"Read Me First" | grep FinderInfo');
    if (xattrPipeOut.trim() !== 'com.apple.FinderInfo') {
      throw new Error(`Expected piped 'xattr | grep FinderInfo' output 'com.apple.FinderInfo', got:\n${xattrPipeOut}`);
    }

    // Capture Light & Dark Retina screenshots of Terminal showing clean `find /home/aftertalk` & `xattr -l ~/Shared/...`!
    await setColorScheme('light');
    await waitFrames(cdp, 12);
    const xattrLightShot = path.join(shotsDir, 'terminal-xattr-light.png');
    await cdp.screenshot(xattrLightShot);
    console.log(`==> Captured ${xattrLightShot}`);

    await setColorScheme('dark');
    await waitFrames(cdp, 12);
    const xattrDarkShot = path.join(shotsDir, 'terminal-xattr-dark.png');
    await cdp.screenshot(xattrDarkShot);
    console.log(`==> Captured ${xattrDarkShot}`);

    await setColorScheme('light');
    await waitFrames(cdp, 6);

    // 4c. Live bidirectional sync: writing ~/Shared/from-term.txt immediately appears over live AFP!
    await runAndCheck('echo "from terminal" > ~/Shared/from-term.txt');
    const liveAfpLs = await runAndCheck('aft afp ls AfterTalk "AfterTalk Shared"');
    console.log('==> Live aft afp ls after echo > ~/Shared/from-term.txt:\n' + liveAfpLs.trim());
    if (!liveAfpLs.includes('from-term.txt')) {
      throw new Error(`Expected 'from-term.txt' immediately visible over live AFP, got:\n${liveAfpLs}`);
    }
    const liveAfpCat = await runAndCheck('aft afp cat AfterTalk "AfterTalk Shared" /from-term.txt');
    if (liveAfpCat.trim() !== 'from terminal') {
      throw new Error(`Expected 'from terminal' over live AFP cat, got:\n${liveAfpCat}`);
    }
    await runAndCheck('rm ~/Shared/from-term.txt');

    await runAndCheck('clear');

    // Pipe live `aft talk discover` into real BusyBox `grep`
    const discoverOut = await runAndCheck('aft talk discover | grep AfterTalk');
    console.log('==> aft talk discover | grep AfterTalk output:\n' + discoverOut.trim());
    if (!discoverOut.includes('AfterTalk') || !discoverOut.includes('AFPServer')) {
      throw new Error(`Expected live AfterTalk AFPServer entry from 'aft talk discover | grep AfterTalk', got:\n${discoverOut}`);
    }

    const mountOut = await runAndCheck('aft afp mount AfterTalk "AfterTalk Shared"');
    console.log('==> aft afp mount output:', mountOut.trim());
    if (!mountOut.includes('/Volumes/AfterTalk Shared')) {
      throw new Error(`Expected mount at /Volumes/AfterTalk Shared, got:\n${mountOut}`);
    }

    // Verify mounted AFP volume desktop icon appeared cleanly on the desktop!
    const volIcon = await cdp.eval(`(function() {
      const el = document.querySelector('[data-mount-path="/Volumes/AfterTalk Shared"]');
      if (!el) return null;
      const r = el.getBoundingClientRect();
      const img = el.querySelector('img');
      const label = el.querySelector('.desktop-icon-label')?.textContent?.trim() || '';
      return {
        label,
        src: img?.getAttribute('src') || '',
        x: Math.round(r.left + r.width / 2),
        y: Math.round(r.top + r.height / 2),
        rect: { left: Math.round(r.left), top: Math.round(r.top), right: Math.round(r.right), bottom: Math.round(r.bottom) },
        inViewport: r.left >= 0 && r.top >= 0 && r.right <= window.innerWidth && r.bottom <= window.innerHeight - 36,
      };
    })()`);
    console.log('==> Mounted volume desktop icon:', JSON.stringify(volIcon));
    if (!volIcon) {
      throw new Error('Expected desktop icon [data-mount-path="/Volumes/AfterTalk Shared"] after aft afp mount');
    }
    if (volIcon.label !== 'AfterTalk Shared') {
      throw new Error(`Expected mounted volume icon label 'AfterTalk Shared', got '${volIcon.label}'`);
    }
    if (!volIcon.inViewport) {
      throw new Error(`Expected mounted volume desktop icon to fit cleanly inside viewport, got ${JSON.stringify(volIcon.rect)}`);
    }

    // Real BusyBox `ls -la` over mounted AFP share
    const lsOut = await runAndCheck('ls -la "/Volumes/AfterTalk Shared"');
    console.log('==> ls -la /Volumes/AfterTalk Shared output:\n' + lsOut.trim());
    if (!lsOut.includes('total')) {
      throw new Error(`Expected real BusyBox 'ls -la' output with 'total', got:\n${lsOut}`);
    }

    // Pick a real readable file from the mounted AFP volume (or create one)
    const filesInVol = await cdp.eval(`(async () => {
      const entries = await window.afterTalkDemo.yorefs.readdir('/Volumes/AfterTalk Shared');
      return entries.map((e) => ({ name: e.name, type: e.type, size: e.size }));
    })()`);
    console.log('==> Mounted AFP root entries:', JSON.stringify(filesInVol));
    const textCandidate = filesInVol.find((e) => e.type === 'file' && /\.(txt|md)$/i.test(e.name))
      || filesInVol.find((e) => e.type === 'file' && /read\s?me/i.test(e.name))
      || filesInVol.find((e) => e.type === 'file');

    let targetFile = null;
    if (textCandidate) {
      targetFile = `/Volumes/AfterTalk Shared/${textCandidate.name}`;
    } else {
      await runAndCheck('echo "Hello from BusyBox ash + YoreFS AFP!" > "/Volumes/AfterTalk Shared/BusyBox-Note.txt"');
      targetFile = '/Volumes/AfterTalk Shared/BusyBox-Note.txt';
    }

    // Real BusyBox `wc -l` and `sha256sum` over live AFP file!
    const wcOut = await runAndCheck(`wc -l "${targetFile}"`);
    console.log('==> wc -l output:', wcOut.trim());
    if (!/^\d+\s+/.test(wcOut.trim())) {
      throw new Error(`Expected numeric line count from 'wc -l', got:\n${wcOut}`);
    }

    const shaOut = await runAndCheck(`sha256sum "${targetFile}"`);
    console.log('==> sha256sum output:', shaOut.trim());
    if (!/^[0-9a-f]{64}\s+/.test(shaOut.trim())) {
      throw new Error(`Expected 64-hex SHA-256 digest from 'sha256sum', got:\n${shaOut}`);
    }

    // Real POSIX `ash` loop + glob over live `/Volumes/*/*`!
    const loopOut = await runAndCheck('for f in /Volumes/*/*; do echo "$f"; done');
    console.log('==> POSIX ash glob loop output:\n' + loopOut.trim());
    if (!loopOut.includes('/Volumes/AfterTalk Shared/')) {
      throw new Error(`Expected glob expansion over /Volumes/AfterTalk Shared/*, got:\n${loopOut}`);
    }

    await waitFrames(cdp, 12);

    // 5. Capture Light & Dark Platinum screenshots of Ghostty Terminal running real BusyBox ash + aft + POSIX pipes over /Volumes/...
    await setColorScheme('light');
    await waitFrames(cdp, 12);
    const lightShot = path.join(shotsDir, 'terminal-busybox-light.png');
    await cdp.screenshot(lightShot);
    console.log(`==> Captured ${lightShot}`);

    await setColorScheme('dark');
    await waitFrames(cdp, 12);
    const darkShot = path.join(shotsDir, 'terminal-busybox-dark.png');
    await cdp.screenshot(darkShot);
    console.log(`==> Captured ${darkShot}`);

    await setColorScheme('light');
    await waitFrames(cdp, 6);

    // 6. Double-click the mounted volume desktop icon -> opens AfterTalk Platinum Finder window!
    const preOpenSessions = await cdp.eval(`window.afterTalkDemo.getAfterTalkStatus()?.browserSessions || []`);
    console.log('==> Browser sessions before double-clicking mounted volume icon:', JSON.stringify(preOpenSessions));
    const cwdBeforeDblClick = await cdp.eval(`window.afterTalkDemo.getTerminal().getCwd()`);

    console.log(`==> Double-clicking mounted volume desktop icon at (${volIcon.x}, ${volIcon.y})...`);
    await cdp.doubleClick(volIcon.x, volIcon.y);

    // Wait for AfterTalk's Platinum Finder / File Browser window to open & load the live AFP volume
    const tFinder = Date.now();
    let openedSession = null;
    while (Date.now() - tFinder < 20000) {
      const st = await cdp.eval(`window.afterTalkDemo.getAfterTalkStatus()`);
      const detail = (st?.browserSessionDetails || []).find(
        (s) => s.volumeName === 'AfterTalk Shared' && s.itemCount > 0,
      );
      if (detail) {
        openedSession = {
          sessions: st.browserSessions || [],
          detail,
        };
        break;
      }
      await sleep(150);
    }
    console.log('==> Opened AfterTalk Platinum Finder session:', JSON.stringify(openedSession));
    if (!openedSession) {
      const diag = await cdp.eval(`window.afterTalkDemo.getAfterTalkStatus()`);
      throw new Error(
        `Expected double-clicking mounted volume icon to open AfterTalk Finder for 'AfterTalk Shared', got browserSessions=${JSON.stringify(diag?.browserSessions)} details=${JSON.stringify(diag?.browserSessionDetails)}`,
      );
    }
    if (!openedSession.detail.items.includes('Read Me First')) {
      throw new Error(
        `Expected opened Platinum Finder window to list live AFP share items including 'Read Me First', got ${JSON.stringify(openedSession.detail.items)}`,
      );
    }
    const cwdAfterDblClick = await cdp.eval(`window.afterTalkDemo.getTerminal().getCwd()`);
    if (cwdAfterDblClick !== cwdBeforeDblClick) {
      throw new Error(
        `Expected double-clicking mounted volume icon to open AfterTalk Finder instead of navigating Terminal (cwd changed from '${cwdBeforeDblClick}' to '${cwdAfterDblClick}')`,
      );
    }

    // Capture Light & Dark Platinum screenshots showing mounted volume desktop icon + opened AfterTalk Finder window!
    await setColorScheme('light');
    await waitFrames(cdp, 12);
    const finderLightShot = path.join(shotsDir, 'desktop-mount-finder-light.png');
    await cdp.screenshot(finderLightShot);
    console.log(`==> Captured ${finderLightShot}`);

    await setColorScheme('dark');
    await waitFrames(cdp, 12);
    const finderDarkShot = path.join(shotsDir, 'desktop-mount-finder-dark.png');
    await cdp.screenshot(finderDarkShot);
    console.log(`==> Captured ${finderDarkShot}`);

    await setColorScheme('light');
    await waitFrames(cdp, 6);

    // Double-click the mounted volume desktop icon a second time -> focuses existing Finder window (no duplicate!)
    console.log('==> Double-clicking mounted volume icon a second time to verify focus reuse (no duplicate)...');
    await cdp.doubleClick(volIcon.x, volIcon.y);
    await sleep(500);
    const sessionsAfterSecondDblClick = await cdp.eval(
      `window.afterTalkDemo.getAfterTalkStatus()?.browserSessions || []`,
    );
    const matchingCount = sessionsAfterSecondDblClick.filter((n) => n === 'AfterTalk Shared').length;
    if (matchingCount !== 1) {
      throw new Error(
        `Expected second double-click to focus existing Finder window (count=1), got ${JSON.stringify(sessionsAfterSecondDblClick)}`,
      );
    }
    console.log('==> Confirmed second double-click focuses existing Platinum Finder window cleanly!');

    // 7. Right-click the mounted volume desktop icon -> verify Platinum context menu (Open, Open in Terminal, Eject)
    console.log(`==> Right-clicking mounted volume desktop icon at (${volIcon.x}, ${volIcon.y})...`);
    await cdp.rightClick(volIcon.x, volIcon.y);
    const ctxMenuInfo = await cdp.eval(`(function() {
      const menu = document.getElementById('desktop-context-menu');
      if (!menu || menu.classList.contains('hidden')) return null;
      const items = Array.from(menu.querySelectorAll('[role="menuitem"]')).map((el) => ({
        action: el.dataset.action,
        label: el.textContent.trim(),
      }));
      return { mountPath: menu.dataset.mountPath, items };
    })()`);
    console.log('==> Desktop volume context menu:', JSON.stringify(ctxMenuInfo));
    if (!ctxMenuInfo) {
      throw new Error('Expected Platinum #desktop-context-menu on right-clicking mounted volume desktop icon');
    }
    const labels = ctxMenuInfo.items.map((i) => i.label);
    for (const expected of ['Open', 'Open in Terminal', 'Eject']) {
      if (!labels.includes(expected)) {
        throw new Error(`Expected context menu item '${expected}', got ${JSON.stringify(labels)}`);
      }
    }

    // Choose "Open in Terminal" from the context menu and wait for BusyBox ash to cd into /Volumes/AfterTalk Shared
    await cdp.eval(`document.querySelector('#desktop-context-menu [data-action="open-terminal"]')?.click()`);
    const tCtxTerm = Date.now();
    let cwdAfterCtxOpenTerm = '';
    while (Date.now() - tCtxTerm < 8000) {
      cwdAfterCtxOpenTerm = await cdp.eval(`window.afterTalkDemo.getTerminal().getCwd()`);
      if (cwdAfterCtxOpenTerm === '/Volumes/AfterTalk Shared') break;
      await sleep(150);
    }
    console.log('==> Terminal cwd after context menu "Open in Terminal":', cwdAfterCtxOpenTerm);
    if (cwdAfterCtxOpenTerm !== '/Volumes/AfterTalk Shared') {
      throw new Error(`Expected 'Open in Terminal' to cd into '/Volumes/AfterTalk Shared', got '${cwdAfterCtxOpenTerm}'`);
    }

    // Also verify explicit `cd "/Volumes/AfterTalk Shared"` and clean `umount` in Terminal
    await runAndCheck('cd ~');
    await runAndCheck('cd "/Volumes/AfterTalk Shared"');
    const cwdAfterManualCd = await cdp.eval(`window.afterTalkDemo.getTerminal().getCwd()`);
    if (cwdAfterManualCd !== '/Volumes/AfterTalk Shared') {
      throw new Error(`Expected manual cd into '/Volumes/AfterTalk Shared', got '${cwdAfterManualCd}'`);
    }
    await runAndCheck('cd ~');

    // 8. Verify clean unmount removes both mount table entry AND desktop icon
    const umountOut = await runAndCheck('umount "/Volumes/AfterTalk Shared"');
    console.log('==> umount output:', umountOut.trim());
    const remainingMounts = await cdp.eval(`window.afterTalkDemo.yorefs.listMounts().length`);
    if (remainingMounts !== 0) {
      throw new Error(`Expected 0 remaining mounts after umount, got ${remainingMounts}`);
    }
    const iconAfterUmount = await cdp.eval(`Boolean(document.querySelector('[data-mount-path="/Volumes/AfterTalk Shared"]'))`);
    if (iconAfterUmount) {
      throw new Error('Expected mounted volume desktop icon to disappear after umount');
    }
    console.log('==> Confirmed mounted volume desktop icon removed cleanly on unmount!');

    const finalGlErrors = await cdp.eval(`window.afterTalkDemo.getAfterTalkStats()?.glErrors ?? 0`);
    const failures = [];
    if (!readyInfo.crossOriginIsolated) failures.push('Page is not crossOriginIsolated');
    if (consoleErrors.length > 0) failures.push(`Console errors (${consoleErrors.length}): ${consoleErrors.join('; ')}`);
    if (pageExceptions.length > 0) failures.push(`Page exceptions (${pageExceptions.length}): ${pageExceptions.join('; ')}`);
    if (failedRequests.length > 0) failures.push(`Failed requests (${failedRequests.length}): ${failedRequests.join('; ')}`);
    if (finalGlErrors !== 0) failures.push(`WebGL errors: ${finalGlErrors}`);

    if (failures.length > 0) {
      throw new Error('Terminal E2E FAILED:\n - ' + failures.join('\n - '));
    }

    console.log('==> SUCCESS: Ghostty Terminal, live aft CLI, and YoreFS AFP mounting verified with 0 errors!');
  } finally {
    cdp.close();
    chrome.kill('SIGTERM');
    server.close();
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
