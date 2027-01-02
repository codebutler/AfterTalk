#!/usr/bin/env node
// verify-persistence-lock.mjs
// Headless Chromium (1440x900 @ 2x, COOP/COEP isolated) end-to-end verification
// and Light/Dark Retina screenshot capture for:
//   1. Full browser persistence (P2P NodeIdentity peerID/peerCode/fingerprint/virtualNetwork,
//      virtual MAC, UserDefaults settings, AfterTalk Shared AFP files, WASI VFS) across reloads.
//   2. Single-tab Web Lock (`navigator.locks`) blocking a second tab with the Mac OS 9 Platinum
//      "AfterTalk is open in another tab" dialog (without booting WASM or emulators).
//   3. Graceful BroadcastChannel handoff ("Open Here") flushing Tab 1, transitioning Tab 1 to
//      the handed-off notice, and booting Tab 2 cleanly with the persisted P2P identity & files.
//   4. Reset Demo Data clearing IndexedDB + localStorage for the current profile cleanly.
//
// Usage:
//   node scripts/wasm/demo/verify-persistence-lock.mjs [dist-dir] [shots-dir]

import fs from 'node:fs';
import path from 'node:path';
import {
  attachErrorTrackers,
  launchHeadlessChrome,
  openTab,
  setColorScheme as setEmulatedColorScheme,
  sleep,
  startIsolatedServer,
  waitFrames,
} from './verify-harness.mjs';

const distDir = path.resolve(process.argv[2] || '.build-wasm-demo/dist');
const shotsDir = path.resolve(process.argv[3] || '/tmp/aftertalk-persistence-shots');
fs.mkdirSync(shotsDir, { recursive: true });

async function waitForDemoReady(cdp, timeoutMs = 45_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const st = await cdp.eval(`window.afterTalkDemo?.isReady ? window.afterTalkDemo.getAfterTalkStatus() : null`);
    if (st && st.nodeAddress && st.serverRunning && st.p2pPeerID) return st;
    await sleep(200);
  }
  throw new Error('Timed out waiting for AfterTalk demo to boot');
}

async function setColorScheme(cdp, scheme) {
  await setEmulatedColorScheme(cdp, scheme, { settleFrames: 18 });
}

async function main() {
  const { server, port } = await startIsolatedServer(distDir);
  const userDataDir = fs.mkdtempSync('/tmp/aftertalk-persist-chrome-');

  const { chrome, cdpPort } = await launchHeadlessChrome({
    userDataDir,
    width: 1440,
    height: 900,
    swiftshaderWebgl: true,
    backgroundThrottlingDisabled: true,
    timeoutMs: 15_000,
  });

  const consoleErrors = [];
  const pageExceptions = [];
  const failedRequests = [];

  const attachWatchers = (cdp, label) => {
    attachErrorTrackers(cdp, { label, consoleErrors, pageExceptions, failedRequests });
  };

  let tab1 = null;
  let tab2 = null;

  try {
    const url = `http://127.0.0.1:${port}/?noautoboot=1&wisp=off&nonostr=1`;
    console.log(`==> [1/4] Booting Tab 1 at ${url}...`);
    tab1 = await openTab(cdpPort, url);
    attachWatchers(tab1.cdp, 'Tab1');

    const boot1 = await waitForDemoReady(tab1.cdp);
    const bridge1 = await tab1.cdp.eval(`window.afterTalkDemo.getP2PSnapshot()`);
    const vfs1 = await tab1.cdp.eval(`window.afterTalkDemo.getVfsPaths()`);
    console.log('==> Tab 1 initial identity:', JSON.stringify({
      p2pPeerID: boot1.p2pPeerID,
      p2pPeerCode: boot1.p2pPeerCode,
      p2pFingerprint: boot1.p2pFingerprint,
      p2pVirtualNetwork: boot1.p2pVirtualNetwork,
      mac: boot1.mac,
      bridgePeerId: bridge1?.peerId,
      vfsCount: vfs1?.length,
    }));
    if (!boot1.p2pPeerID || boot1.p2pPeerID.length < 32 || !boot1.p2pPeerCode.startsWith('aft1')) {
      throw new Error(`Invalid initial P2P identity: ${JSON.stringify(boot1)}`);
    }

    // Mutate state: change appearance setting (UserDefaults) AND write a real file to AfterTalk Shared over live AFP 2.2!
    const writeRes = await tab1.cdp.eval(`(async () => {
      window.afterTalkDemo.setAppearanceMode('dark');
      const conn = await window.afterTalkDemo.callTool('afp_connect', { server: window.afterTalkDemo.getAfterTalkStatus().serverName, volume: 'AfterTalk Shared', credentials: { mode: 'guest' } });
      const connJson = JSON.parse(conn.content[0].text);
      if (conn.isError || !connJson.session_id) throw new Error('afp_connect failed: ' + conn.content[0].text);
      const wr = await window.afterTalkDemo.callTool('afp_write_file', {
        session_id: connJson.session_id,
        volume: 'AfterTalk Shared',
        path: '/Persisted Note.txt',
        content: 'Hello from persistent IndexedDB AfterTalk Shared!',
        encoding: 'utf8',
      });
      await window.afterTalkDemo.callTool('afp_disconnect', { session_id: connJson.session_id });
      if (wr.isError) throw new Error('afp_write_file failed: ' + wr.content[0].text);
      // Also write a file directly in ~/Shared via VFS (simulating Terminal) and verify live AFP visibility!
      await window.afterTalkDemo.yorefs.writeFile('/home/aftertalk/Shared/from-term.txt', 'from terminal\\n');
      const conn2 = await window.afterTalkDemo.callTool('afp_connect', { server: window.afterTalkDemo.getAfterTalkStatus().serverName, volume: 'AfterTalk Shared', credentials: { mode: 'guest' } });
      const conn2Json = JSON.parse(conn2.content[0].text);
      const liveLs = await window.afterTalkDemo.callTool('afp_ls', { session_id: conn2Json.session_id, volume: 'AfterTalk Shared', path: '/' });
      const liveRd = await window.afterTalkDemo.callTool('afp_read_file', { session_id: conn2Json.session_id, volume: 'AfterTalk Shared', path: '/from-term.txt', encoding: 'utf8' });
      await window.afterTalkDemo.callTool('afp_disconnect', { session_id: conn2Json.session_id });
      const flushStats = await window.afterTalkDemo.flushPersistence();
      const readMeXattrs = await window.afterTalkDemo.yorefs.listXattr('/home/aftertalk/Shared/Read Me First');
      return {
        statusAfterMutate: window.afterTalkDemo.getAfterTalkStatus(),
        flushStats,
        vfsPaths: window.afterTalkDemo.getVfsPaths(),
        liveLs: JSON.parse(liveLs.content[0].text),
        liveRd: JSON.parse(liveRd.content[0].text),
        readMeXattrs,
      };
    })()`);
    const legacyPaths = writeRes.vfsPaths.filter((p) => p.includes('shared-volume') || p.endsWith('/manifest.json'));
    console.log('==> Mutated & flushed persistence:', JSON.stringify({
      appearanceMode: writeRes.statusAfterMutate.appearanceMode,
      flushStats: writeRes.flushStats,
      hasIdentityFile: writeRes.vfsPaths.includes('/home/aftertalk/.config/aftertalk/p2p_identity_wasi.json'),
      hasDefaultsPlist: writeRes.vfsPaths.includes('/home/aftertalk/.config/aftertalk/user_defaults_wasi.plist'),
      hasSharedNote: writeRes.vfsPaths.includes('/home/aftertalk/Shared/Persisted Note.txt'),
      hasTermFileInVfs: writeRes.vfsPaths.includes('/home/aftertalk/Shared/from-term.txt'),
      legacyPathsCount: legacyPaths.length,
      liveTermFileText: writeRes.liveRd?.content ?? writeRes.liveRd?.text ?? '',
      readMeXattrs: writeRes.readMeXattrs,
    }));
    if (legacyPaths.length > 0) {
      throw new Error(`Expected ZERO legacy shared-volume/manifest.json paths, found: ${JSON.stringify(legacyPaths)}`);
    }
    if (!writeRes.vfsPaths.includes('/home/aftertalk/Shared/Persisted Note.txt')) {
      throw new Error(`Expected AFP-written file at /home/aftertalk/Shared/Persisted Note.txt, got VFS paths: ${JSON.stringify(writeRes.vfsPaths)}`);
    }
    if ((writeRes.liveRd?.content ?? writeRes.liveRd?.text ?? '') !== 'from terminal\n') {
      throw new Error(`Expected Terminal-created ~/Shared/from-term.txt to be immediately readable over live AFP, got: ${JSON.stringify(writeRes.liveRd)}`);
    }
    if (!writeRes.readMeXattrs.includes('com.apple.FinderInfo') || !writeRes.readMeXattrs.includes('com.apple.ResourceFork')) {
      throw new Error(`Expected Read Me First xattrs to include FinderInfo & ResourceFork, got: ${JSON.stringify(writeRes.readMeXattrs)}`);
    }
    if (writeRes.statusAfterMutate.appearanceMode !== 2) {
      throw new Error(`Expected appearanceMode === 2 after setAppearanceMode('dark'), got ${writeRes.statusAfterMutate.appearanceMode}`);
    }

    // Reload Tab 1 and assert EVERYTHING survived!
    console.log('==> [2/4] Reloading Tab 1 and asserting P2P identity + settings + AFP file survived...');
    await tab1.cdp.send('Page.reload', { ignoreCache: true });
    const bootReload = await waitForDemoReady(tab1.cdp);
    const bridgeReload = await tab1.cdp.eval(`window.afterTalkDemo.getP2PSnapshot()`);

    const readBack = await tab1.cdp.eval(`(async () => {
      const conn = await window.afterTalkDemo.callTool('afp_connect', { server: window.afterTalkDemo.getAfterTalkStatus().serverName, volume: 'AfterTalk Shared', credentials: { mode: 'guest' } });
      const connJson = JSON.parse(conn.content[0].text);
      const ls = await window.afterTalkDemo.callTool('afp_ls', { session_id: connJson.session_id, volume: 'AfterTalk Shared', path: '/' });
      const rd = await window.afterTalkDemo.callTool('afp_read_file', { session_id: connJson.session_id, volume: 'AfterTalk Shared', path: '/Persisted Note.txt', encoding: 'utf8' });
      const rdTerm = await window.afterTalkDemo.callTool('afp_read_file', { session_id: connJson.session_id, volume: 'AfterTalk Shared', path: '/from-term.txt', encoding: 'utf8' });
      await window.afterTalkDemo.callTool('afp_disconnect', { session_id: connJson.session_id });
      const readMeXattrsAfter = await window.afterTalkDemo.yorefs.listXattr('/home/aftertalk/Shared/Read Me First');
      return {
        ls: JSON.parse(ls.content[0].text),
        rd: JSON.parse(rd.content[0].text),
        rdTerm: JSON.parse(rdTerm.content[0].text),
        readMeXattrsAfter,
      };
    })()`);

    const persistedFileText = readBack.rd?.content ?? readBack.rd?.text ?? '';
    const persistedTermText = readBack.rdTerm?.content ?? readBack.rdTerm?.text ?? '';
    console.log('==> Post-reload verification:', JSON.stringify({
      samePeerID: bootReload.p2pPeerID === boot1.p2pPeerID,
      samePeerCode: bootReload.p2pPeerCode === boot1.p2pPeerCode,
      sameFingerprint: bootReload.p2pFingerprint === boot1.p2pFingerprint,
      sameVirtualNetwork: bootReload.p2pVirtualNetwork === boot1.p2pVirtualNetwork,
      sameMAC: bootReload.mac === boot1.mac,
      sameBridgePeerId: bridgeReload.peerId === bridge1.peerId,
      appearanceMode: bootReload.appearanceMode,
      persistedFileText,
      persistedTermText,
      readMeXattrsAfter: readBack.readMeXattrsAfter,
    }));

    if (
      bootReload.p2pPeerID !== boot1.p2pPeerID ||
      bootReload.p2pPeerCode !== boot1.p2pPeerCode ||
      bootReload.p2pFingerprint !== boot1.p2pFingerprint ||
      bootReload.p2pVirtualNetwork !== boot1.p2pVirtualNetwork ||
      bootReload.mac !== boot1.mac ||
      bridgeReload.peerId !== bridge1.peerId
    ) {
      throw new Error(`Identity or MAC changed across reload! Before=${JSON.stringify(boot1)} After=${JSON.stringify(bootReload)}`);
    }
    if (bootReload.appearanceMode !== 2) {
      throw new Error(`Appearance setting did not persist across reload: got ${bootReload.appearanceMode}`);
    }
    if (persistedFileText !== 'Hello from persistent IndexedDB AfterTalk Shared!') {
      throw new Error(`Persisted AFP file content mismatch: ${JSON.stringify(readBack)}`);
    }
    if (persistedTermText !== 'from terminal\n') {
      throw new Error(`Persisted Terminal file content mismatch across reload: ${JSON.stringify(readBack.rdTerm)}`);
    }
    if (!readBack.readMeXattrsAfter.includes('com.apple.FinderInfo') || !readBack.readMeXattrsAfter.includes('com.apple.ResourceFork')) {
      throw new Error(`Read Me First xattrs did not survive reload: ${JSON.stringify(readBack.readMeXattrsAfter)}`);
    }

    // Restore appearanceMode to 'system' and flush so Light/Dark screenshots follow emulated media cleanly
    await tab1.cdp.eval(`(async () => {
      window.afterTalkDemo.setAppearanceMode('system');
      await window.afterTalkDemo.flushPersistence();
    })()`);

    // 3. Single-Tab Lock & BroadcastChannel Handoff E2E
    console.log('==> [3/4] Opening Tab 2 to same /demo/ URL while Tab 1 holds the Web Lock...');
    tab2 = await openTab(cdpPort, url);
    attachWatchers(tab2.cdp, 'Tab2');

    // Wait for Tab 2 to show the Platinum blocked dialog
    const blockDeadline = Date.now() + 15_000;
    let blockedInfo = null;
    while (Date.now() < blockDeadline) {
      blockedInfo = await tab2.cdp.eval(`({
        profileState: window.afterTalkProfile?.state || null,
        hasDemo: Boolean(window.afterTalkDemo),
        overlayVisible: Boolean(document.getElementById('profile-lock-overlay')),
        title: document.getElementById('profile-lock-title')?.textContent || '',
        body: document.getElementById('profile-lock-body')?.textContent || '',
        btnText: document.getElementById('profile-lock-action-btn')?.textContent || '',
      })`);
      if (blockedInfo.profileState === 'blocked' && blockedInfo.overlayVisible) break;
      await sleep(150);
    }
    console.log('==> Tab 2 blocked state:', JSON.stringify(blockedInfo));
    if (
      blockedInfo.profileState !== 'blocked' ||
      blockedInfo.hasDemo !== false ||
      blockedInfo.title !== 'AfterTalk is open in another tab' ||
      blockedInfo.btnText !== 'Open Here'
    ) {
      throw new Error(`Tab 2 single-tab lock check failed: ${JSON.stringify(blockedInfo)}`);
    }

    // Capture Light & Dark Retina screenshots of the Platinum blocked-tab dialog!
    await setColorScheme(tab2.cdp, 'light');
    await tab2.cdp.screenshot(path.join(shotsDir, 'profile-lock-dialog-light.png'));
    await setColorScheme(tab2.cdp, 'dark');
    await tab2.cdp.screenshot(path.join(shotsDir, 'profile-lock-dialog-dark.png'));
    console.log('==> Captured profile-lock-dialog-light.png & profile-lock-dialog-dark.png');

    // Click "Open Here" in Tab 2 to trigger graceful BroadcastChannel handoff!
    console.log('==> Clicking "Open Here" in Tab 2 to trigger BroadcastChannel handoff...');
    await tab2.cdp.eval(`document.getElementById('profile-lock-action-btn').click()`);

    const boot2 = await waitForDemoReady(tab2.cdp);
    const tab1AfterHandoff = await tab1.cdp.eval(`({
      profileState: window.afterTalkProfile?.state || null,
      overlayVisible: Boolean(document.getElementById('profile-lock-overlay')),
      title: document.getElementById('profile-lock-title')?.textContent || '',
      btnText: document.getElementById('profile-lock-action-btn')?.textContent || '',
    })`);
    const tab2FileCheck = await tab2.cdp.eval(`(async () => {
      const conn = await window.afterTalkDemo.callTool('afp_connect', { server: window.afterTalkDemo.getAfterTalkStatus().serverName, volume: 'AfterTalk Shared', credentials: { mode: 'guest' } });
      const connJson = JSON.parse(conn.content[0].text);
      const rd = await window.afterTalkDemo.callTool('afp_read_file', { session_id: connJson.session_id, volume: 'AfterTalk Shared', path: '/Persisted Note.txt', encoding: 'utf8' });
      await window.afterTalkDemo.callTool('afp_disconnect', { session_id: connJson.session_id });
      return JSON.parse(rd.content[0].text);
    })()`);

    const tab2FileText = tab2FileCheck?.content ?? tab2FileCheck?.text ?? '';
    console.log('==> Post-handoff verification:', JSON.stringify({
      tab1AfterHandoff,
      tab2SamePeerID: boot2.p2pPeerID === boot1.p2pPeerID,
      tab2SameFingerprint: boot2.p2pFingerprint === boot1.p2pFingerprint,
      tab2SameMAC: boot2.mac === boot1.mac,
      tab2FileText,
    }));

    if (tab1AfterHandoff.profileState !== 'handed-off' || !tab1AfterHandoff.overlayVisible) {
      throw new Error(`Expected Tab 1 to transition to handed-off notice: ${JSON.stringify(tab1AfterHandoff)}`);
    }
    if (
      boot2.p2pPeerID !== boot1.p2pPeerID ||
      boot2.p2pFingerprint !== boot1.p2pFingerprint ||
      boot2.mac !== boot1.mac ||
      tab2FileText !== 'Hello from persistent IndexedDB AfterTalk Shared!'
    ) {
      throw new Error('Tab 2 did not preserve persisted identity/files after handoff');
    }

    // Capture Light & Dark Retina screenshots of post-handoff persisted state (Peers Settings + Virtual Network Popover)!
    await tab2.cdp.eval(`window.afterTalkDemo.serviceAction('p2p', true, 1)`);
    await tab2.cdp.eval(`window.afterTalkDemo.openNetworkPopover()`);
    await setColorScheme(tab2.cdp, 'light');
    await tab2.cdp.screenshot(path.join(shotsDir, 'persisted-state-light.png'));
    await setColorScheme(tab2.cdp, 'dark');
    await tab2.cdp.screenshot(path.join(shotsDir, 'persisted-state-dark.png'));
    await tab2.cdp.eval(`window.afterTalkDemo.closeNetworkPopover()`);
    console.log('==> Captured persisted-state-light.png & persisted-state-dark.png');

    // 4. Verify Reset Demo Data clears IndexedDB + localStorage cleanly!
    console.log('==> [4/4] Verifying Reset Demo Data clears identity & custom files cleanly...');
    await tab2.cdp.eval(`window.afterTalkDemo.resetPersistence({ reload: true })`);
    await sleep(600);
    const bootAfterReset = await waitForDemoReady(tab2.cdp);
    const lsAfterReset = await tab2.cdp.eval(`(async () => {
      const conn = await window.afterTalkDemo.callTool('afp_connect', { server: window.afterTalkDemo.getAfterTalkStatus().serverName, volume: 'AfterTalk Shared', credentials: { mode: 'guest' } });
      const connJson = JSON.parse(conn.content[0].text);
      const ls = await window.afterTalkDemo.callTool('afp_ls', { session_id: connJson.session_id, volume: 'AfterTalk Shared', path: '/' });
      await window.afterTalkDemo.callTool('afp_disconnect', { session_id: connJson.session_id });
      return JSON.parse(ls.content[0].text);
    })()`);

    const resetNames = (lsAfterReset.entries || []).map((e) => e.name);
    console.log('==> Post-reset verification:', JSON.stringify({
      newPeerIDGenerated: bootAfterReset.p2pPeerID !== boot1.p2pPeerID,
      customFileRemoved: !resetNames.includes('Persisted Note.txt'),
      welcomeRestored: resetNames.includes('Read Me First'),
    }));
    if (
      bootAfterReset.p2pPeerID === boot1.p2pPeerID ||
      resetNames.includes('Persisted Note.txt') ||
      !resetNames.includes('Read Me First')
    ) {
      throw new Error(`Reset Demo Data verification failed: newID=${bootAfterReset.p2pPeerID}, names=${JSON.stringify(resetNames)}`);
    }

    const atStats = await tab2.cdp.eval(`window.afterTalkDemo.getAfterTalkStats()`);
    const failures = [];
    if (consoleErrors.length > 0) failures.push(`Console errors: ${consoleErrors.join('; ')}`);
    if (pageExceptions.length > 0) failures.push(`Page exceptions: ${pageExceptions.join('; ')}`);
    if (failedRequests.length > 0) failures.push(`Failed requests: ${failedRequests.join('; ')}`);
    if (atStats?.glErrors !== 0) failures.push(`WebGL errors: ${atStats?.glErrors}`);
    if (failures.length > 0) {
      throw new Error('Persistence & Single-Tab Lock E2E FAILED:\n - ' + failures.join('\n - '));
    }

    console.log('==> SUCCESS: Browser persistence (P2P identity, settings, AFP volume), single-tab Web Lock + BroadcastChannel handoff, and Reset Demo Data all verified with 0 errors!');
  } finally {
    tab2?.cdp?.close();
    tab1?.cdp?.close();
    chrome.kill('SIGTERM');
    server.close();
    try { fs.rmSync(userDataDir, { recursive: true, force: true }); } catch {}
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
